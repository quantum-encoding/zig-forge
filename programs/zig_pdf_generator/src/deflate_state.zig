const std = @import("std");
const flate = std.compress.flate;

/// A zlib stream's working memory, about 300 KB. Create it on the heap: apps
/// draw documents on threads with 512 KB of stack.
pub const DeflateState = struct {
    compressor: flate.Compress,
    window: [flate.max_window_len]u8,

    /// `Compress.init` returns the whole struct, so its caller's frame holds one.
    /// Not inlined, so that frame is gone before anything is compressed.
    pub noinline fn start(state: *DeflateState, out: *std.Io.Writer) !void {
        state.compressor = try .init(out, &state.window, .zlib, .level_6);
    }
};
