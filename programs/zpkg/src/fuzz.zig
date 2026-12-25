//! Mutated and random input for every parser. `zig build test` runs a fixed number of rounds;
//! `zig build fuzz -- SECONDS [SEED]` goes on for longer. What is checked: no panic, no leak outside the
//! arena, bounded memory, and that nothing altered passes for signed.

const std = @import("std");
const data = @import("testdata");
const zpkg = @import("root.zig");
const crashfs = @import("crashfs.zig");
const boot_tests = @import("boot_tests.zig");
const Allocator = std.mem.Allocator;

/// Far above what any input here may need: a parser that asks for more is wrong.
const memory = 64 << 20;

const tokens = [_][]const u8{
    "{",    "}",        "[",     "]",      "\"",      "\\",               ":",       ",",      "null",                 "-1",     "0",       "1e9",     "9223372036854775808",
    "\x00", "\xff",     "../",   "/",      "..",      "keyids",           "version", "signed", "threshold",            "ustar",  "7777777", "\\u0000", "[[[[[[[[[[[[[[[[[[[[[[[[[[",
    "size", "path",     "files", "keyval", "ed25519", "9999999999999999", "etc/",    ".zpkg/", "2040-01-01T00:00:00Z", "sha256", "roles",   "=",       ">=",
    "<",    "-----END",
};

fn mutate(a: Allocator, r: std.Random, seed_input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, seed_input);
    for (0..r.uintAtMost(usize, 6)) |_| {
        const n = out.items.len;
        const at = r.uintAtMost(usize, n);
        switch (r.uintLessThan(u8, 7)) {
            0 => if (at < n) {
                out.items[at] = r.int(u8);
            },
            1 => if (at < n) {
                out.items[at] ^= @as(u8, 1) << r.int(u3);
            },
            2 => out.shrinkRetainingCapacity(at),
            3 => try out.insertSlice(a, at, tokens[r.uintLessThan(usize, tokens.len)]),
            4 => {
                const len = r.uintAtMost(usize, @min(n - at, 600));
                try out.insertSlice(a, r.uintAtMost(usize, n), try a.dupe(u8, out.items[at..][0..len]));
            },
            5 => {
                const len = r.uintAtMost(usize, @min(n - at, 600));
                try out.replaceRange(a, at, len, "");
            },
            // A header changed on purpose has its checksum right, so that the checks behind it are reached.
            else => if (n >= 512) {
                const b = r.uintLessThan(usize, n / 512) * 512;
                out.items[b + r.uintLessThan(usize, 512)] = if (r.boolean()) r.int(u8) else '0' + r.uintLessThan(u8, 8);
                zpkg.tar.writeChecksum(out.items[b..][0..512]);
            },
        }
    }
    return out.items;
}

fn noise(a: Allocator, r: std.Random) ![]u8 {
    const out = try a.alloc(u8, r.uintAtMost(usize, 2000));
    r.bytes(out);
    return out;
}

const Target = enum { unpack, manifest, root, json, version, slot, state, link, key, date, disk };

pub fn round(gpa: Allocator, buffer: []u8, seed: u64) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var fixed: std.heap.FixedBufferAllocator = .init(buffer);
    const bounded = fixed.allocator();
    const a = arena.allocator();
    const manifest_bytes = data.gnu_tar[512..][0..2515];
    switch (r.enumValue(Target)) {
        .unpack => {
            const input = if (r.uintLessThan(u8, 8) == 0) data.hostile[r.uintLessThan(usize, data.hostile.len)].bytes else data.gnu_tar;
            const bytes = try mutate(a, r, input);
            var disk: crashfs.CrashFs = try .init(a);
            try disk.fs().mkdirNew("store");
            var in: std.Io.Reader = .fixed(bytes);
            const ok = if (zpkg.package.unpack(bounded, disk.fs(), &in, "store/x")) |_| true else |e| if (e == error.OutOfMemory) return e else false;
            if ((try disk.fs().list(a, "")).len != 1 or (try disk.fs().list(a, "store")).len > 1) return error.Escaped;
            // An archive that is accepted is exactly the one its manifest makes.
            if (ok) {
                const m = try zpkg.manifest.Manifest.parse(a, (try disk.fs().readFile(a, "store/x/.zpkg/manifest.json", 1 << 22)).?);
                for (m.files) |f| if (try disk.fs().lstat(try std.fmt.allocPrint(a, "store/x/{s}", .{f.path})) == null) return error.Missing;
            }
        },
        .manifest => {
            const bytes = try mutate(a, r, manifest_bytes);
            if (zpkg.manifest.Manifest.parse(bounded, bytes)) |m| {
                // What is accepted can be written, and is read back the same.
                const again = try zpkg.manifest.Manifest.parse(a, try m.encode(a));
                if (!again.info.eql(m.info) or again.files.len != m.files.len) return error.Differs;
            } else |e| if (e == error.OutOfMemory) return e;
        },
        .root => {
            const bytes = try mutate(a, r, data.openssl_root);
            if (zpkg.tuf.loadRoot(bounded, bytes, .{ .ed25519_only = r.boolean(), .computed_keyids = r.boolean() })) |_| {
                const got = try zpkg.json.canonical(a, try zpkg.json.get(try zpkg.json.object(try zpkg.json.parse(a, bytes)), "signed"));
                const want = try zpkg.json.canonical(a, try zpkg.json.get(try zpkg.json.object(try zpkg.json.parse(a, data.openssl_root)), "signed"));
                if (!std.mem.eql(u8, got, want)) return error.Forged;
            } else |e| if (e == error.OutOfMemory) return e;
        },
        .json => {
            const bytes = if (r.boolean()) try noise(a, r) else try mutate(a, r, data.openssl_root);
            if (zpkg.json.parse(bounded, bytes)) |v| {
                _ = zpkg.json.canonical(bounded, v) catch |e| if (e == error.OutOfMemory) return e;
            } else |e| if (e == error.OutOfMemory) return e;
        },
        .version => {
            const x = try mutate(a, r, ">=1.2.0-rc.1,<2.0.0+b");
            const y = try mutate(a, r, "1.2.0-rc.1+build.5");
            const v = zpkg.version.parse(y) catch return;
            if (zpkg.version.order(v, v) != .eq) return error.NotEqualToItself;
            if (zpkg.version.Constraint.parse(x)) |c| _ = c.allows(v) else |_| {}
        },
        .slot => {
            var whole: [200]u8 = undefined;
            zpkg.slots.encode(&whole, 5, "the payload of a slot");
            const bytes = try mutate(a, r, &whole);
            if (zpkg.slots.decode(bytes)) |d| {
                if (d.seq != 5 or !std.mem.eql(u8, d.payload, "the payload of a slot")) return error.Forged;
            }
        },
        .state => {
            const s: zpkg.state.State = .{ .status = .trial, .tries = 2, .target = .{ .number = 3, .kernel = .{ .path = "a/b" } } };
            const bytes = try mutate(a, r, &s.encode());
            if (zpkg.state.State.decode(bytes)) |d| {
                const b = d.boot();
                _ = b.next.encode();
                _ = b.next.giveUp().next.live();
            }
        },
        .link => {
            const path = try mutate(a, r, "share/a/link");
            const target = try mutate(a, r, "../../bin/x");
            if (!zpkg.tar.safePath(path) or !zpkg.tar.safeLink(path, target)) return;
            var depth: isize = @intCast(std.mem.count(u8, path, "/"));
            var it = std.mem.splitScalar(u8, target, '/');
            while (it.next()) |p| {
                if (std.mem.eql(u8, p, "..")) depth -= 1;
                if (depth < 0) return error.Escaped;
            }
        },
        .key => {
            const pem = "-----BEGIN PUBLIC KEY-----\nMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE\nAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\n-----END PUBLIC KEY-----\n";
            const scheme = r.enumValue(zpkg.keys.Scheme);
            const k: zpkg.keys.Key = .{ .id = "x", .scheme = scheme, .public = try mutate(a, r, pem) };
            const sig = try mutate(a, r, "3006020101020101");
            if (k.verify(bounded, "message", sig)) return error.Forged;
        },
        .disk => {
            // Copying the image is what takes time here.
            if (r.uintLessThan(u8, 8) != 0) return;
            const ext4 = r.boolean();
            const files = if (ext4) data.ext4_files else data.ext2_files;
            var m: boot_tests.Machine = try .init(a, if (ext4) data.ext4_fs else data.ext2_fs);
            try m.put(0, 1, .{ .status = .trial, .tries = 3, .target = try boot_tests.generation(2, files), .good = try boot_tests.generation(1, files) });
            // Where metadata is, mostly.
            for (0..r.uintAtMost(usize, 12)) |_| {
                const at = if (r.boolean()) 1024 + r.uintLessThan(usize, 400) else r.uintLessThan(usize, 400 << 10);
                m.image[at] = if (r.boolean()) r.int(u8) else m.image[r.uintLessThan(usize, 400 << 10)];
            }
            const v = zpkg.ext4.Volume.open(m.io().disk) catch return;
            for ([_][]const u8{ "holes", "many/a-file-with-a-name-of-some-length-0190", "zpkg/store/1-base-1.0.0/boot/kernel" }) |path| {
                const i = v.find(path) catch continue;
                if (i.size > 1 << 21) continue;
                v.read(i, 0, try a.alloc(u8, @intCast(i.size))) catch {};
            }
            switch (zpkg.boot.choose(m.io())) {
                .kernel => |k| {
                    const want = try boot_tests.generation(k.generation, files);
                    if (!std.mem.eql(u8, &zpkg.json.hexDigest(k.image), &std.fmt.bytesToHex(want.kernel.sha256, .lower))) return error.Forged;
                },
                else => {},
            }
        },
        .date => if (zpkg.time.parse(try mutate(a, r, "2040-02-29T23:59:59Z"))) |t| {
            if (zpkg.time.parse(&zpkg.time.format(t)) != t) return error.Differs;
        },
    }
}

test "fuzz: 20000 rounds over every parser" {
    const buffer = try std.testing.allocator.alloc(u8, memory);
    defer std.testing.allocator.free(buffer);
    for (0..20000) |seed| round(std.testing.allocator, buffer, seed) catch |e| {
        std.debug.print("seed {d}\n", .{seed});
        return e;
    };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const seconds = if (args.len > 1) try std.fmt.parseInt(i64, args[1], 10) else 60;
    const first = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 1 << 32;
    const buffer = try init.gpa.alloc(u8, memory);
    defer init.gpa.free(buffer);
    const clock: std.Io.Clock = .awake;
    const start = clock.now(init.io).nanoseconds;
    var seed = first;
    while (@divFloor(clock.now(init.io).nanoseconds - start, std.time.ns_per_s) < seconds) {
        for (0..1000) |_| {
            round(init.gpa, buffer, seed) catch |e| {
                std.debug.print("seed {d}: {t}\n", .{ seed, e });
                return e;
            };
            seed += 1;
        }
    }
    std.debug.print("{d} rounds from seed {d}, clean\n", .{ seed - first, first });
}
