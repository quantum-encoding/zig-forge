//! For the tests: reading CCTV's files, and sources of bytes and randomness.

const std = @import("std");
const Allocator = std.mem.Allocator;
const age = @import("root.zig");
pub const guard = @import("guard");

pub const Vector = struct {
    expect: Expect = .success,
    payload: ?[32]u8 = null,
    file_key: ?[16]u8 = null,
    identities: std.ArrayList([]const u8) = .empty,
    passphrases: std.ArrayList([]const u8) = .empty,
    armored: bool = false,
    file: []const u8 = "",

    pub const Expect = enum { success, @"no match", @"HMAC failure", @"header failure", @"armor failure", @"payload failure" };

    pub fn parse(gpa: Allocator, text: []const u8) !Vector {
        var v: Vector = .{};
        errdefer v.deinit(gpa);
        var compressed = false;
        var rest = text;
        while (true) {
            const n = std.mem.indexOfScalar(u8, rest, '\n') orelse return error.BadVector;
            const line = rest[0..n];
            rest = rest[n + 1 ..];
            if (line.len == 0) break;
            const colon = std.mem.indexOf(u8, line, ": ") orelse return error.BadVector;
            const value = line[colon + 2 ..];
            const Key = enum { expect, payload, @"file key", identity, passphrase, armored, compressed, comment };
            switch (std.meta.stringToEnum(Key, line[0..colon]) orelse return error.BadVector) {
                .expect => v.expect = std.meta.stringToEnum(Expect, value) orelse return error.BadVector,
                .payload => {
                    var hash: [32]u8 = undefined;
                    if ((try std.fmt.hexToBytes(&hash, value)).len != 32) return error.BadVector;
                    v.payload = hash;
                },
                .@"file key" => {
                    // Some vectors are about keys that are too long.
                    if (value.len != 32) continue;
                    var key: [16]u8 = undefined;
                    _ = try std.fmt.hexToBytes(&key, value);
                    v.file_key = key;
                },
                .identity => try v.identities.append(gpa, value),
                .passphrase => try v.passphrases.append(gpa, value),
                .armored => v.armored = true,
                .compressed => compressed = true,
                .comment => {},
            }
        }
        if (compressed) {
            var in: std.Io.Reader = .fixed(rest);
            var window: [std.compress.flate.max_window_len]u8 = undefined;
            var inflate: std.compress.flate.Decompress = .init(&in, .zlib, &window);
            v.file = try inflate.reader.allocRemaining(gpa, .limited(32 << 20));
        } else v.file = try gpa.dupe(u8, rest);
        return v;
    }

    pub fn deinit(v: *Vector, gpa: Allocator) void {
        v.identities.deinit(gpa);
        v.passphrases.deinit(gpa);
        gpa.free(v.file);
    }
};

pub const Identities = struct {
    list: std.ArrayList(age.Identity) = .empty,
    owned: std.ArrayList(Any) = .empty,

    const Any = union(enum) { x25519: *age.x25519.Identity, hybrid: *age.hybrid.Identity, scrypt: *age.scrypt.Identity };

    pub fn add(ids: *Identities, gpa: Allocator, text: []const u8) !void {
        if (age.x25519.Identity.parse(text)) |x| {
            try ids.own(gpa, "x25519", x);
        } else |_| try ids.own(gpa, "hybrid", try age.hybrid.Identity.parse(text));
    }

    pub fn addPassphrase(ids: *Identities, gpa: Allocator, text: []const u8) !void {
        try ids.own(gpa, "scrypt", age.scrypt.Identity{ .passphrase = text });
    }

    fn own(ids: *Identities, gpa: Allocator, comptime kind: []const u8, value: anytype) !void {
        const T = std.meta.Child(@FieldType(Any, kind));
        const p = try gpa.create(T);
        p.* = value;
        errdefer gpa.destroy(p);
        try ids.owned.append(gpa, @unionInit(Any, kind, p));
        try ids.list.append(gpa, p.identity());
    }

    pub fn deinit(ids: *Identities, gpa: Allocator) void {
        for (ids.owned.items) |any| switch (any) {
            inline else => |p| gpa.destroy(p),
        };
        ids.owned.deinit(gpa);
        ids.list.deinit(gpa);
    }
};

/// The randomness of CCTV's testkit: a fixed file key, and for the rest ChaCha20's key stream.
pub const TestkitRandom = struct {
    file_key: [16]u8,
    given: bool = false,
    at: usize = 0,

    pub fn entropy(r: *TestkitRandom) age.Entropy {
        return .{ .context = r, .fillFn = fill };
    }

    fn fill(context: ?*const anyopaque, out: []u8) age.Entropy.Error!void {
        const r: *TestkitRandom = @ptrCast(@alignCast(@constCast(context.?)));
        if (!r.given) {
            r.given = true;
            @memcpy(out, &r.file_key);
            return;
        }
        var stream: [1024]u8 = undefined;
        if (r.at + out.len > stream.len) return error.EntropyUnavailable;
        std.crypto.stream.chacha.ChaCha20IETF.stream(&stream, 0, "TEST RANDOMNESS TEST RANDOMNESS!".*, @splat(0));
        @memcpy(out, stream[r.at..][0..out.len]);
        r.at += out.len;
    }
};

/// Gives a few bytes at a time, like a slow pipe.
pub const Trickle = struct {
    bytes: []const u8,
    at: usize = 0,
    /// Fails here instead of going on.
    fail_at: ?usize = null,
    interface: std.Io.Reader,

    pub fn init(bytes: []const u8, buffer: []u8) Trickle {
        return .{ .bytes = bytes, .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 } };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const t: *Trickle = @fieldParentPtr("interface", r);
        if (t.fail_at) |n| if (t.at >= n) return error.ReadFailed;
        if (t.at == t.bytes.len) return error.EndOfStream;
        // Steps of changing size; large ones for files that are not small.
        const step = if (t.bytes.len > 1 << 16) 4099 else 1 + t.at % 5;
        const n = try w.write(limit.sliceConst(t.bytes[t.at..][0..@min(step, t.bytes.len - t.at)]));
        t.at += n;
        return n;
    }
};
