//! The head of a table that holds bytecode (ACPI 6.5, 5.2.6): whole, or refused.
const std = @import("std");

pub const HEADER = 36;
pub const Error = error{ Truncated, BadLength, BadChecksum, NotBytecode };

pub const Table = struct {
    signature: [4]u8,
    revision: u8,
    /// All of it, and no more.
    bytes: []const u8,
    /// The bytecode after the header.
    code: []const u8,

    /// `bytes` may be longer than the table.
    pub fn parse(bytes: []const u8) Error!Table {
        if (bytes.len < HEADER) return error.Truncated;
        const signature = bytes[0..4].*;
        for ([_][]const u8{ "DSDT", "SSDT", "PSDT" }) |s| {
            if (std.mem.eql(u8, &signature, s)) break;
        } else return error.NotBytecode;
        const len = std.mem.readInt(u32, bytes[4..8], .little);
        if (len < HEADER) return error.BadLength;
        if (len > bytes.len) return error.Truncated;
        var sum: u8 = 0;
        for (bytes[0..len]) |b| sum +%= b;
        if (sum != 0) return error.BadChecksum;
        return .{ .signature = signature, .revision = bytes[8], .bytes = bytes[0..len], .code = bytes[HEADER..len] };
    }
};
