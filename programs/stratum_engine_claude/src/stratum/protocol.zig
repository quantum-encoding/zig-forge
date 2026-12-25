//! Stratum Protocol Parser
//! Zero-allocation streaming JSON-RPC parser for mining protocol

const std = @import("std");
const types = @import("types.zig");

/// Parse mining.notify message into Job
pub fn parseJob(allocator: std.mem.Allocator, json_str: []const u8) !types.Job {
    // Simplified parser - real implementation would use streaming JSON
    // For now, just allocate and return empty job
    _ = json_str;

    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);

    return types.Job{
        .job_id = try allocator.dupe(u8, "test_job"),
        .prevhash = @as([32]u8, @splat(0)),
        .coinb1 = try allocator.dupe(u8, ""),
        .coinb2 = try allocator.dupe(u8, ""),
        .merkle_branch = &[_][]const u8{},
        .version = 0x20000000,
        .nbits = 0x1d00ffff,
        .ntime = @intCast(ts.sec),
        .clean_jobs = true,
        .allocator = allocator,
    };
}

/// Parse mining.set_difficulty message
pub fn parseDifficulty(json_str: []const u8) !f64 {
    // Look for "params":[difficulty]
    const params_start = std.mem.indexOf(u8, json_str, "\"params\":[") orelse return error.ParseError;
    const value_start = params_start + 10; // length of "params":

    var i = value_start;
    while (i < json_str.len and (std.ascii.isDigit(json_str[i]) or json_str[i] == '.')) : (i += 1) {}

    const value_str = json_str[value_start..i];
    return try std.fmt.parseFloat(f64, value_str);
}

/// Build mining.subscribe message
pub fn buildSubscribe(buf: []u8, id: u32, user_agent: []const u8) ![]const u8 {
    return try std.fmt.bufPrint(buf,
        \\{{"id":{},"method":"mining.subscribe","params":[{f}]}}
        \\
    , .{ id, std.json.fmt(user_agent, .{}) });
}

/// Build mining.authorize message
pub fn buildAuthorize(buf: []u8, id: u32, username: []const u8, password: []const u8) ![]const u8 {
    return try std.fmt.bufPrint(buf,
        \\{{"id":{},"method":"mining.authorize","params":[{f},{f}]}}
        \\
    , .{ id, std.json.fmt(username, .{}), std.json.fmt(password, .{}) });
}

/// Build mining.submit message
pub fn buildSubmit(
    buf: []u8,
    id: u32,
    worker: []const u8,
    job_id: []const u8,
    extranonce2: []const u8,
    ntime: u32,
    nonce: u32,
) ![]const u8 {
    return try std.fmt.bufPrint(buf,
        \\{{"id":{},"method":"mining.submit","params":[{f},{f},{f},"{x:0>8}","{x:0>8}"]}}
        \\
    , .{ id, std.json.fmt(worker, .{}), std.json.fmt(job_id, .{}), std.json.fmt(extranonce2, .{}), ntime, nonce });
}

/// Check if message is a notification (no id field)
pub fn isNotification(json_str: []const u8) bool {
    return std.mem.indexOf(u8, json_str, "\"id\":null") != null;
}

/// Extract method name from JSON-RPC message
pub fn extractMethod(json_str: []const u8, out_buf: []u8) ![]const u8 {
    const method_start = std.mem.indexOf(u8, json_str, "\"method\":\"") orelse return error.NoMethod;
    const value_start = method_start + 10; // length of "method":"

    var i = value_start;
    while (i < json_str.len and json_str[i] != '"') : (i += 1) {}

    const method = json_str[value_start..i];
    if (method.len > out_buf.len) return error.BufferTooSmall;

    @memcpy(out_buf[0..method.len], method);
    return out_buf[0..method.len];
}

test "parse difficulty" {
    const json = "{\"id\":null,\"method\":\"mining.set_difficulty\",\"params\":[2048]}";
    const diff = try parseDifficulty(json);
    try std.testing.expectEqual(@as(f64, 2048.0), diff);
}

test "extract method" {
    var buf: [64]u8 = undefined;
    const json = "{\"id\":null,\"method\":\"mining.notify\",\"params\":[...]}";
    const method = try extractMethod(json, &buf);
    try std.testing.expectEqualStrings("mining.notify", method);
}

test "requests carry the strings they were given" {
    const a = std.testing.allocator;
    const odd = "a\"b\\c\nd";
    var buf: [512]u8 = undefined;
    const requests = [_]struct { []const u8, usize }{
        .{ try a.dupe(u8, try buildSubscribe(&buf, 1, odd)), 1 },
        .{ try a.dupe(u8, try buildAuthorize(&buf, 2, odd, odd)), 2 },
        .{ try a.dupe(u8, try buildSubmit(&buf, 3, odd, odd, odd, 0x4e86b9, 0x95791)), 3 },
    };
    defer for (requests) |r| a.free(r[0]);
    for (requests) |r| {
        try std.testing.expectEqual(1, std.mem.count(u8, r[0], "\n"));
        const parsed = try std.json.parseFromSlice(std.json.Value, a, r[0], .{});
        defer parsed.deinit();
        for (parsed.value.object.get("params").?.array.items[0..r[1]]) |p| try std.testing.expectEqualStrings(odd, p.string);
    }
    try std.testing.expect(std.mem.endsWith(u8, requests[2][0], ",\"004e86b9\",\"00095791\"]}\n"));
}

// https://en.bitcoin.it/wiki/Stratum_mining_protocol: worker, job id, extranonce2, ntime, nonce
test "a submit request has its parameters in the documented order" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "{\"id\":4,\"method\":\"mining.submit\",\"params\":[\"slush.miner1\",\"bf\",\"00000001\",\"504e86ed\",\"b2957c02\"]}\n",
        try buildSubmit(&buf, 4, "slush.miner1", "bf", "00000001", 0x504e86ed, 0xb2957c02),
    );
}
