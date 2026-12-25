//! What generated code imports.

const schema = @import("schema.zig");

pub const Message = schema.Message;
pub const Enum = schema.Enum;
pub const Field = schema.Field;
pub const Map = @import("map.zig").Map;
pub const Extension = @import("extension.zig").Extension;
pub const Method = @import("service.zig").Method;
pub const inf = @import("std").math.inf(f64);
pub const nan = @import("std").math.nan(f64);

/// The files under google/protobuf that come with the library.
pub const google = struct {
    pub const any = @import("google/protobuf/any.pb.zig");
    pub const api = @import("google/protobuf/api.pb.zig");
    pub const descriptor = @import("google/protobuf/descriptor.pb.zig");
    pub const duration = @import("google/protobuf/duration.pb.zig");
    pub const empty = @import("google/protobuf/empty.pb.zig");
    pub const field_mask = @import("google/protobuf/field_mask.pb.zig");
    pub const source_context = @import("google/protobuf/source_context.pb.zig");
    pub const @"struct" = @import("google/protobuf/struct.pb.zig");
    pub const timestamp = @import("google/protobuf/timestamp.pb.zig");
    pub const @"type" = @import("google/protobuf/type.pb.zig");
    pub const wrappers = @import("google/protobuf/wrappers.pb.zig");
};
