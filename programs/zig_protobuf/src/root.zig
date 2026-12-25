//! zig_protobuf: Protocol Buffers, the binary format and the JSON mapping, for messages that
//! `zprotoc` generated.

const binary = @import("binary.zig");
const runtime = @import("runtime.zig");

pub const decode = binary.decode;
pub const DecodeOptions = binary.DecodeOptions;
pub const KnownExtension = binary.KnownExtension;
pub const DecodeError = binary.DecodeError;
pub const encode = binary.encode;
pub const encodeAlloc = binary.encodeAlloc;
pub const encodedLen = binary.encodedLen;
pub const EncodeError = binary.EncodeError;

pub const json = @import("json.zig");
pub const wire = @import("wire.zig");
pub const schema = @import("schema.zig");

// For generated code.
pub const Message = runtime.Message;
pub const Enum = runtime.Enum;
pub const Field = runtime.Field;
pub const Map = runtime.Map;
pub const Extension = runtime.Extension;
pub const Method = runtime.Method;
pub const inf = runtime.inf;
pub const nan = runtime.nan;
pub const google = runtime.google;
