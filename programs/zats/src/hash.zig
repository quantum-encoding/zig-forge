//! Hash tables whose keys strangers choose. With a hash that everybody can compute, names can be
//! made that all fall into one place, and each then costs as much as there are.

const std = @import("std");
const random = @import("random.zig");

/// One for the process, made when it is first needed.
var secret: [16]u8 = @splat(0);
var state: std.atomic.Value(enum(u8) { none, making, made }) = .init(.none);

fn key() *const [16]u8 {
    while (state.load(.acquire) != .made) {
        if (state.cmpxchgStrong(.none, .making, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
            continue;
        }
        // A system without random bytes gets tables that work and can be guessed.
        random.fill(&secret) catch {};
        state.store(.made, .release);
    }
    return &secret;
}

const SipHash = std.crypto.auth.siphash.SipHash64(1, 3);

pub fn of(number: u64, text: []const u8) u64 {
    var h: SipHash = .init(key());
    h.update(std.mem.asBytes(&number));
    h.update(text);
    return h.finalInt();
}

/// Stands for a text of any length.
pub fn id(text: []const u8) [16]u8 {
    var out: [16]u8 = undefined;
    std.crypto.auth.siphash.SipHash128(2, 4).create(&out, text, key());
    return out;
}

pub const Context = struct {
    pub fn hash(_: Context, text: []const u8) u64 {
        return of(0, text);
    }
    pub fn eql(_: Context, a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }
};

pub fn NameMap(comptime V: type) type {
    return std.HashMapUnmanaged([]const u8, V, Context, std.hash_map.default_max_load_percentage);
}

test "the hash depends on a secret, the number and the text" {
    const with = struct {
        fn with(k: [16]u8) u64 {
            var h: SipHash = .init(&k);
            h.update(&@as([8]u8, @splat(0)));
            h.update("a");
            return h.finalInt();
        }
    }.with;
    const h = (Context{}).hash("a");
    try std.testing.expectEqual(with(secret), h);
    try std.testing.expect(!std.mem.allEqual(u8, &secret, 0));
    try std.testing.expect(h != with(@splat(0)));
    try std.testing.expect(h != of(1, "a"));
    try std.testing.expect(h != (Context{}).hash("b"));
}

test "names that collide under a hash with a known seed" {
    // Eight bytes that are a constant of Wyhash make the eight behind them count for nothing.
    const name = "q".* ++ @as([31]u8, @splat('q')) ++ std.mem.toBytes(@as(u64, 0x589965cc75374cc3)) ++ "00000000".* ++ @as([32]u8, @splat('z'));
    var other = name;
    other[47] = '1';
    try std.testing.expectEqual(std.hash.Wyhash.hash(0, &name), std.hash.Wyhash.hash(0, &other));
    try std.testing.expect((Context{}).hash(&name) != (Context{}).hash(&other));
    const ctx: @import("router.zig").KeyContext = .{};
    try std.testing.expect(ctx.hash(.{ .conn_id = 0, .sid = &name }) != ctx.hash(.{ .conn_id = 0, .sid = &other }));
    // Every table that strangers fill is one of these.
    const JetStream = @import("jetstream.zig").JetStream;
    inline for (.{
        @FieldType(@import("trie.zig").SubjectTrie(u64).Node, "children"),
        @FieldType(JetStream, "streams"),
        @FieldType(JetStream, "consumers"),
        @FieldType(@import("store/index.zig").Index(void), "subjects"),
    }) |Map| try std.testing.expect(Map == NameMap(@FieldType(Map.KV, "value")));
}
