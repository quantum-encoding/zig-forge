//! A compiler for .proto files: descriptors, and Zig source.

const std = @import("std");
pub const link = @import("link.zig");
pub const generate = @import("generate.zig");
pub const strip = @import("strip.zig");
pub const Linker = link.Linker;
pub const Source = link.Source;
pub const Problem = link.Problem;

const protos = @import("protos");

/// The text of google/protobuf/X.proto for the files that come with the library.
pub fn bundledSource(path: []const u8) ?[]const u8 {
    const name = generate.bundledName(path) orelse return null;
    inline for (generate.bundled) |b| if (std.mem.eql(u8, name, b)) return @field(protos, b);
    return null;
}
