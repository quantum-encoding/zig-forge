//! Trust anchors from PEM text, for programs without a system store to scan.
const std = @import("std");
const Bundle = std.crypto.Certificate.Bundle;

/// Largest PEM input read.
pub const max_len = 4 << 20;

pub const Error = error{ BadPem, OutOfMemory };

/// Add every certificate in `pem` to `bundle`. Expired ones are left out, as `Bundle` does.
pub fn addRoots(gpa: std.mem.Allocator, bundle: *Bundle, pem: []const u8, unix_seconds: i64) Error!void {
    if (pem.len > max_len) return error.BadPem;
    const begin = "-----BEGIN CERTIFICATE-----";
    const end = "-----END CERTIFICATE-----";
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    var rest = pem;
    while (std.mem.find(u8, rest, begin)) |at| {
        rest = rest[at + begin.len ..];
        const stop = std.mem.find(u8, rest, end) orelse return error.BadPem;
        const body = rest[0..stop];
        rest = rest[stop + end.len ..];
        const start: u32 = @intCast(bundle.bytes.items.len);
        errdefer bundle.bytes.shrinkRetainingCapacity(start);
        try bundle.bytes.ensureUnusedCapacity(gpa, body.len);
        const n = decoder.decode(bundle.bytes.unusedCapacitySlice(), body) catch return error.BadPem;
        bundle.bytes.items.len += n;
        bundle.parseCert(gpa, start, unix_seconds) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadPem,
        };
    }
}
