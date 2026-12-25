//! Runs one story of http2jp/hpack-test-case through the decoder (test support).

const std = @import("std");
const hpack = @import("http2").hpack;

pub const Stats = struct { cases: usize = 0, fields: usize = 0 };

pub const Story = struct {
    cases: []const Case,

    pub const Case = struct {
        wire: []const u8,
        header_table_size: ?u32 = null,
        /// One-member objects, in order.
        headers: []const std.json.ArrayHashMap([]const u8),
    };
};

pub const max_table = 65536;

/// The header list a case names, as fields.
pub fn fieldsOf(arena: std.mem.Allocator, case: Story.Case) ![]hpack.Field {
    const out = try arena.alloc(hpack.Field, case.headers.len);
    for (out, case.headers) |*f, h| {
        if (h.map.count() != 1) return error.BadStory;
        f.* = .{ .name = h.map.keys()[0], .value = h.map.values()[0] };
    }
    return out;
}

/// Decode every case in order over one compression context and compare with the story.
pub fn check(gpa: std.mem.Allocator, json: []const u8) !Stats {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const story = try std.json.parseFromSliceLeaky(Story, arena, json, .{ .ignore_unknown_fields = true });

    var decoder = try hpack.Decoder.init(gpa, max_table);
    defer decoder.deinit(gpa);
    var list = try hpack.FieldList.init(gpa, 1 << 20);
    defer list.deinit(gpa);

    var stats: Stats = .{};
    for (story.cases) |case| {
        if (case.header_table_size) |n| decoder.setLimit(n);
        const wire = try arena.alloc(u8, case.wire.len / 2);
        _ = try std.fmt.hexToBytes(wire, case.wire);
        try decoder.decode(wire, &list);
        if (list.too_large) return error.TooLarge;
        const want = try fieldsOf(arena, case);
        if (want.len != list.count) return error.FieldCount;
        for (want, list.fields()) |w, g| {
            if (!std.mem.eql(u8, w.name, g.name) or !std.mem.eql(u8, w.value, g.value)) return error.FieldMismatch;
        }
        stats.cases += 1;
        stats.fields += want.len;
    }
    return stats;
}
