//! Forces analysis of every entry point for the freestanding targets (build.zig).
const std = @import("std");
const wg = @import("root.zig");

comptime {
    _ = &wg.config.parse;
    _ = &wg.config.write;
    for (@typeInfo(wg.Device).@"struct".decl_names) |name| _ = &@field(wg.Device, name);
}
