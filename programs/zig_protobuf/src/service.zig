//! What generated code says about an RPC method.

pub const Kind = enum { unary, client_stream, server_stream, bidi };

pub fn Method(comptime RequestType: type, comptime ResponseType: type, comptime full_path: []const u8, comptime how: Kind) type {
    return struct {
        pub const Request = RequestType;
        pub const Response = ResponseType;
        /// "/package.Service/Method", the :path of a gRPC call.
        pub const path = full_path;
        pub const kind = how;
    };
}
