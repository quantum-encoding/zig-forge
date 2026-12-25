//! The .proto files that come with the library: Google's, from protobuf 37.1 (LICENSE beside this).

pub const any = @embedFile("google/protobuf/any.proto");
pub const api = @embedFile("google/protobuf/api.proto");
pub const descriptor = @embedFile("google/protobuf/descriptor.proto");
pub const duration = @embedFile("google/protobuf/duration.proto");
pub const empty = @embedFile("google/protobuf/empty.proto");
pub const field_mask = @embedFile("google/protobuf/field_mask.proto");
pub const source_context = @embedFile("google/protobuf/source_context.proto");
pub const @"struct" = @embedFile("google/protobuf/struct.proto");
pub const timestamp = @embedFile("google/protobuf/timestamp.proto");
pub const @"type" = @embedFile("google/protobuf/type.proto");
pub const wrappers = @embedFile("google/protobuf/wrappers.proto");
