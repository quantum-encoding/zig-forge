//! Forces analysis of the core's entry points for the freestanding targets (build.zig).
const http2 = @import("root.zig");

comptime {
    _ = &http2.huffman.encode;
    _ = &http2.huffman.decode;
    _ = &http2.huffman.encodedLen;
    _ = &http2.hpack.Decoder.init;
    _ = &http2.hpack.Decoder.decode;
    _ = &http2.hpack.Decoder.setLimit;
    _ = &http2.hpack.Encoder.init;
    _ = &http2.hpack.Encoder.encode;
    _ = &http2.hpack.Encoder.setLimit;

    _ = &http2.Connection.init;
    _ = &http2.Connection.receive;
    _ = &http2.Connection.open;
    _ = &http2.Connection.respond;
    _ = &http2.Connection.sendData;
    _ = &http2.Connection.sendTrailers;
    _ = &http2.Connection.release;
    _ = &http2.Connection.shutdown;

    _ = &http2.Server.init;
    _ = &http2.Server.receive;
    _ = &http2.serve;
    _ = &http2.Client.init;
    _ = &http2.Client.fetch;
    _ = &http2.Client.close;
}
