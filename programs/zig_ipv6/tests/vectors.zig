//! Reading the tab-separated vector files.

const std = @import("std");
const ipv6 = @import("zig_ipv6");

/// An address written in a test.
pub fn ip(text: []const u8) ipv6.Address {
    return ipv6.Address.parse(text) catch @panic("bad address in a test");
}

/// Rows of a vector file, comment lines left out.
pub const Rows = struct {
    lines: std.mem.TokenIterator(u8, .scalar),

    pub fn init(text: []const u8) Rows {
        return .{ .lines = std.mem.tokenizeScalar(u8, text, '\n') };
    }

    pub fn next(r: *Rows) ?Row {
        while (r.lines.next()) |line| {
            if (line[0] != '#') return .{ .fields = std.mem.splitScalar(u8, line, '\t') };
        }
        return null;
    }
};

pub const Row = struct {
    fields: std.mem.SplitIterator(u8, .scalar),

    pub fn str(r: *Row) []const u8 {
        return r.fields.next() orelse @panic("vector row has too few fields");
    }

    pub fn hex(r: *Row, buf: []u8) []const u8 {
        return std.fmt.hexToBytes(buf, r.str()) catch @panic("bad hex in a vector file");
    }

    pub fn int(r: *Row, T: type) T {
        return std.fmt.parseInt(T, r.str(), 0) catch @panic("bad integer in a vector file");
    }
};

/// One of scapy's frames in messages.tsv, by name.
pub fn message(name: []const u8, buf: *[2048]u8) []const u8 {
    var rows: Rows = .init(@embedFile("messages.tsv"));
    while (rows.next()) |r| {
        var row = r;
        if (std.mem.eql(u8, row.str(), name)) return row.hex(buf);
    }
    @panic("no such message vector");
}
