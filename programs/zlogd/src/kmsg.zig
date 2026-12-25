//! A record of /dev/kmsg (Documentation/ABI/testing/dev-kmsg):
//! `priority,sequence,microseconds,flags[,more];text\n KEY=value\n...`
const std = @import("std");
const syslog = @import("syslog.zig");

pub const Record = struct {
    priority: syslog.Priority,
    seq: u64,
    monotonic_us: u64,
    /// Still escaped (`\xNN`); see `unescape`.
    text: []const u8,
    /// Dictionary lines, each ` KEY=value\n`.
    dict: []const u8,

    pub fn dictIterator(r: Record) DictIterator {
        return .{ .rest = r.dict };
    }
};

pub const DictIterator = struct {
    rest: []const u8,
    pub fn next(it: *DictIterator) ?struct { key: []const u8, value: []const u8 } {
        while (it.rest.len > 0) {
            const end = std.mem.findScalar(u8, it.rest, '\n') orelse it.rest.len;
            const line = it.rest[0..end];
            it.rest = it.rest[@min(end + 1, it.rest.len)..];
            if (line.len < 2 or line[0] != ' ') continue;
            const eq = std.mem.findScalar(u8, line, '=') orelse continue;
            return .{ .key = line[1..eq], .value = line[eq + 1 ..] };
        }
        return null;
    }
};

fn number(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    for (s) |c| if (c < '0' or c > '9') return null;
    return std.fmt.parseInt(u64, s, 10) catch null;
}

pub fn parse(s: []const u8) ?Record {
    const semi = std.mem.findScalar(u8, s, ';') orelse return null;
    var fields = std.mem.splitScalar(u8, s[0..semi], ',');
    const pri = number(fields.next().?) orelse return null;
    const seq = number(fields.next() orelse return null) orelse return null;
    const us = number(fields.next() orelse return null) orelse return null;
    // The flags and anything a later kernel adds.
    _ = fields.next() orelse return null;
    const body = s[semi + 1 ..];
    const nl = std.mem.findScalar(u8, body, '\n') orelse body.len;
    return .{
        // Facilities past local7 can be injected through /dev/kmsg; count them as local7.
        .priority = .{ .facility = @fromBackingInt(@intCast(@min(pri >> 3, 23))), .severity = @fromBackingInt(@intCast(pri & 7)) },
        .seq = seq,
        .monotonic_us = us,
        .text = body[0..nl],
        .dict = body[@min(nl + 1, body.len)..],
    };
}

/// Undo `\xNN` into `out`, which must be at least as long as `s`.
pub fn unescape(s: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s.len - i >= 4 and s[i] == '\\' and s[i + 1] == 'x' and std.ascii.isHex(s[i + 2]) and std.ascii.isHex(s[i + 3])) {
            out[n] = std.fmt.parseInt(u8, s[i + 2 ..][0..2], 16) catch unreachable;
            n += 1;
            i += 4;
            continue;
        }
        out[n] = s[i];
        n += 1;
        i += 1;
    }
    return out[0..n];
}
