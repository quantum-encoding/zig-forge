//! Frame codec against http2jp/http2-frame-test-case (all 34 cases, bundled verbatim with the
//! sha256 of each file).

const std = @import("std");
const http2 = @import("http2");
const frame = http2.frame;
const testing = std.testing;

const Suite = struct {
    cases: []const struct { file: []const u8, case: Case },

    const Case = struct {
        wire: []const u8,
        @"error": ?[]const u32,
        frame: ?struct { length: u24, type: u8, flags: u8, stream_identifier: u31, frame_payload: std.json.Value },
    };
};

fn int(v: std.json.Value, key: []const u8) i64 {
    return switch (v.object.get(key) orelse .null) {
        .integer => |n| n,
        else => -1,
    };
}

fn str(v: std.json.Value, key: []const u8) []const u8 {
    return v.object.get(key).?.string;
}

test "http2-frame-test-case: 34 of 34" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const suite = try std.json.parseFromSliceLeaky(Suite, arena, @embedFile("testdata/http2-frame-test-case/cases.json"), .{ .ignore_unknown_fields = true });
    var good: usize = 0;
    var bad: usize = 0;
    for (suite.cases) |entry| {
        errdefer std.debug.print("case {s}\n", .{entry.file});
        const c = entry.case;
        const wire = try arena.alloc(u8, c.wire.len / 2);
        _ = try std.fmt.hexToBytes(wire, c.wire);
        const h: frame.Header = .read(wire[0..9]);
        if (c.@"error") |codes| {
            // The case that is only too long is refused by the header, before any payload.
            const code: u32 = if (h.length > frame.min_max_frame_size) 6 else if (frame.parse(h, wire[9..][0..h.length])) |_|
                return error.Accepted
            else |e| switch (e) {
                error.FrameSize => 6,
                error.Protocol, error.ZeroIncrement => 1,
            };
            try testing.expect(std.mem.indexOfScalar(u32, codes, code) != null);
            bad += 1;
            continue;
        }
        const want = c.frame.?;
        try testing.expectEqual(want.length, h.length);
        try testing.expectEqual(want.type, @backingInt(h.type));
        try testing.expectEqual(want.flags, h.flags);
        try testing.expectEqual(want.stream_identifier, h.stream);
        try testing.expectEqualSlices(u8, wire[0..9], &h.write());
        const p = want.frame_payload;
        switch (try frame.parse(h, wire[9..])) {
            .data => |d| try testing.expectEqualStrings(str(p, "data"), d.data),
            .headers => |x| {
                try testing.expectEqualStrings(str(p, "header_block_fragment"), x.block);
                if (x.priority) |pr| {
                    try testing.expectEqual(int(p, "stream_dependency"), pr.depends_on);
                    try testing.expectEqual(int(p, "weight"), @as(i64, pr.weight) + 1);
                    try testing.expectEqual(p.object.get("exclusive").?.bool, pr.exclusive);
                } else try testing.expectEqual(-1, int(p, "stream_dependency"));
            },
            .priority => |pr| {
                try testing.expectEqual(int(p, "stream_dependency"), pr.depends_on);
                try testing.expectEqual(int(p, "weight"), @as(i64, pr.weight) + 1);
            },
            .rst_stream => |code| try testing.expectEqual(int(p, "error_code"), @backingInt(code)),
            .settings => |records| {
                var it: frame.SettingIterator = .{ .rest = records };
                for (p.object.get("settings").?.array.items) |pair| {
                    const s = it.next().?;
                    try testing.expectEqual(pair.array.items[0].integer, @backingInt(s.id));
                    try testing.expectEqual(pair.array.items[1].integer, s.value);
                }
                try testing.expectEqual(null, it.next());
            },
            .push_promise => |x| {
                try testing.expectEqual(int(p, "promised_stream_id"), x.promised);
                try testing.expectEqualStrings(str(p, "header_block_fragment"), x.block);
            },
            .ping => |o| try testing.expectEqualStrings(str(p, "opaque_data"), o),
            .goaway => |g| {
                try testing.expectEqual(int(p, "last_stream_id"), g.last_stream);
                try testing.expectEqual(int(p, "error_code"), @backingInt(g.code));
                try testing.expectEqualStrings(str(p, "additional_debug_data"), g.debug);
            },
            .window_update => |n| try testing.expectEqual(int(p, "window_size_increment"), n),
            .continuation => |b| try testing.expectEqualStrings(str(p, "header_block_fragment"), b),
            .unknown => return error.Unknown,
        }
        good += 1;
    }
    try testing.expectEqual(12, good);
    try testing.expectEqual(22, bad);
}
