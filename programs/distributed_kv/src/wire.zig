//! Messages of peers, and replies to clients, as bytes.

const std = @import("std");
const raft = @import("raft.zig");
const kv = @import("kv.zig");
const replica = @import("replica.zig");
const Writer = std.Io.Writer;

const entry_header = 8 + 1 + 4;

pub fn encode(m: raft.Message, w: *Writer) Writer.Error!void {
    try w.writeByte(@intFromEnum(m.body));
    for ([_]u64{ m.from, m.to, m.term }) |n| try w.writeInt(u64, n, .little);
    switch (m.body) {
        .vote => |v| {
            try w.writeInt(u64, v.last_index, .little);
            try w.writeInt(u64, v.last_term, .little);
            try w.writeByte(@intFromBool(v.pre));
        },
        .vote_answer => |v| {
            try w.writeByte(@intFromBool(v.granted));
            try w.writeByte(@intFromBool(v.pre));
        },
        .append => |a| {
            for ([_]u64{ a.prev_index, a.prev_term, a.commit, a.round, a.confirmed }) |n| try w.writeInt(u64, n, .little);
            try w.writeInt(u32, @intCast(a.entries.len), .little);
            for (a.entries) |e| {
                try w.writeInt(u64, e.term, .little);
                try w.writeByte(@intFromEnum(e.kind));
                try w.writeInt(u32, @intCast(e.data.len), .little);
                try w.writeAll(e.data);
            }
        },
        .append_answer => |a| {
            try w.writeByte(@intFromBool(a.ok));
            try w.writeInt(u64, a.match, .little);
            try w.writeInt(u64, a.round, .little);
            try w.writeInt(u64, a.wall_ms, .little);
        },
        .receiving => {},
    }
}

/// `arena` takes the list of entries; their data stays in `bytes`.
pub fn decode(arena: std.mem.Allocator, bytes: []const u8) error{ Invalid, OutOfMemory }!raft.Message {
    var r: Reader = .{ .rest = bytes };
    const tag = std.enums.fromInt(std.meta.Tag(raft.Message.Body), try r.int(u8)) orelse return error.Invalid;
    var m: raft.Message = .{ .from = try r.int(u64), .to = try r.int(u64), .term = try r.int(u64), .body = undefined };
    m.body = switch (tag) {
        .vote => .{ .vote = .{ .last_index = try r.int(u64), .last_term = try r.int(u64), .pre = try r.boolean() } },
        .vote_answer => .{ .vote_answer = .{ .granted = try r.boolean(), .pre = try r.boolean() } },
        .append => .{ .append = .{ .prev_index = try r.int(u64), .prev_term = try r.int(u64), .commit = try r.int(u64), .round = try r.int(u64), .confirmed = try r.int(u64), .entries = entries: {
            const n = try r.int(u32);
            if (n > r.rest.len / entry_header) return error.Invalid;
            const entries = try arena.alloc(raft.Entry, n);
            for (entries) |*e| e.* = .{
                .term = try r.int(u64),
                .kind = std.enums.fromInt(raft.Kind, try r.int(u8)) orelse return error.Invalid,
                .data = try r.take(try r.int(u32)),
            };
            break :entries entries;
        } } },
        .append_answer => .{ .append_answer = .{ .ok = try r.boolean(), .match = try r.int(u64), .round = try r.int(u64), .wall_ms = try r.int(u64) } },
        .receiving => .receiving,
    };
    if (r.rest.len > 0) return error.Invalid;
    return m;
}

pub fn encodeReply(r: replica.Reply, w: *Writer) Writer.Error!void {
    try w.writeByte(@intFromEnum(r.status));
    try w.writeInt(u64, r.version, .little);
    try w.writeInt(u64, r.index, .little);
    try w.writeByte(@intFromBool(r.leader != null));
    try w.writeInt(u64, r.leader orelse 0, .little);
    try w.writeByte(@intFromEnum(r.body));
    switch (r.body) {
        .none => {},
        .value, .keys => |b| try w.writeAll(b),
    }
}

pub fn decodeReply(bytes: []const u8) error{Invalid}!replica.Reply {
    var r: Reader = .{ .rest = bytes };
    const status = std.enums.fromInt(kv.Status, try r.int(u8)) orelse return error.Invalid;
    const version = try r.int(u64);
    const index = try r.int(u64);
    const led = try r.boolean();
    const leader = try r.int(u64);
    const kind = try r.int(u8);
    if (kind == 0 and r.rest.len > 0) return error.Invalid;
    return .{
        .status = status,
        .version = version,
        .index = index,
        .leader = if (led) leader else null,
        .body = switch (kind) {
            0 => .none,
            1 => .{ .value = r.rest },
            2 => .{ .keys = r.rest },
            else => return error.Invalid,
        },
    };
}

/// The keys of a list, one after the other.
pub const Keys = struct {
    r: Reader,

    pub fn init(bytes: []const u8) Keys {
        return .{ .r = .{ .rest = bytes } };
    }
    pub fn next(k: *Keys) error{Invalid}!?[]const u8 {
        if (k.r.rest.len == 0) return null;
        return try k.r.take(try k.r.int(u16));
    }
};

const Reader = struct {
    rest: []const u8,

    fn take(r: *Reader, n: usize) error{Invalid}![]const u8 {
        if (n > r.rest.len) return error.Invalid;
        defer r.rest = r.rest[n..];
        return r.rest[0..n];
    }
    fn int(r: *Reader, comptime T: type) error{Invalid}!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }
    fn boolean(r: *Reader) error{Invalid}!bool {
        return switch (try r.int(u8)) {
            0 => false,
            1 => true,
            else => error.Invalid,
        };
    }
};
