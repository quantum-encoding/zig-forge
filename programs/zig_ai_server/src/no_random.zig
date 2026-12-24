//! For tests: an `Io` that has no random bytes to give, as where the system refuses them.
//! `random`, which cannot fail, gives zeros, so that a key made with it would show.

const std = @import("std");

var table: std.Io.VTable = undefined;

pub fn io(from: std.Io) std.Io {
    table = from.vtable.*;
    table.random = struct {
        fn f(_: ?*anyopaque, buf: []u8) void {
            @memset(buf, 0);
        }
    }.f;
    table.randomSecure = struct {
        fn f(_: ?*anyopaque, _: []u8) std.Io.RandomSecureError!void {
            return error.EntropyUnavailable;
        }
    }.f;
    return .{ .userdata = from.userdata, .vtable = &table };
}
