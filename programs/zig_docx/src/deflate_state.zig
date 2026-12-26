//! A deflate stream's working memory, set up where it will live.

const std = @import("std");
const flate = std.compress.flate;
const Compress = flate.Compress;

/// About 300 KB. Create it on the heap: apps draw documents on threads with
/// 512 KB of stack.
pub const DeflateState = struct {
    compressor: Compress,
    window: [flate.max_window_len]u8,

    /// What `Compress.init` does at level 6, field by field. `init` returns the
    /// struct by value, which puts one to four copies of it, 100 to 690 KB, on
    /// the stack. `out` must have a buffer of more than 8 bytes.
    pub fn start(state: *DeflateState, out: *std.Io.Writer, container: flate.Container) !void {
        comptime {
            // A field std adds would be left unset here.
            std.debug.assert(std.meta.fieldNames(Compress).len == 9);
            std.debug.assert(std.meta.fieldNames(@FieldType(Compress, "buffered_tokens")).len == 5);
            std.debug.assert(std.meta.fieldNames(@FieldType(Compress, "lookup")).len == 3);
        }
        std.debug.assert(out.buffer.len > 8);
        try out.writeAll(container.header());

        const c = &state.compressor;
        c.writer = .{ .buffer = &state.window, .vtable = vtable };
        c.history_len = 0;
        c.history_end_unhashed = false;
        c.bit_writer = .init(out);
        c.buffered_tokens.pos = 0;
        c.buffered_tokens.n = 0;
        @memset(&c.buffered_tokens.lit_freqs, 0);
        @memset(&c.buffered_tokens.dist_freqs, 0);
        @memset(&c.lookup.head, .{ .value = std.math.maxInt(u15), .is_null = true });
        c.lookup.chain_pos = std.math.maxInt(u15);
        c.container = container;
        c.opts = .level_6;
        c.hasher = .init(container);
    }
};

/// The compressor's own functions, which std keeps private.
const vtable = blk: {
    var out_buf: [16]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var window: [flate.max_window_len]u8 = undefined;
    // zig-lens-ignore: CATCH-UNREACHABLE runs at compile time, where it is a compile error
    const c = Compress.init(&out, &window, .raw, .level_6) catch unreachable;
    break :blk c.writer.vtable;
};

test "a stream started in place writes the same bytes as Compress.init" {
    const a = std.testing.allocator;
    const data = try a.alloc(u8, 200_000);
    defer a.free(data);
    var prng = std.Random.DefaultPrng.init(1);
    // Repeats near and far, with some noise, over more than one window.
    for (data, 0..) |*b, i| b.* = if (prng.random().uintLessThan(u8, 8) == 0) prng.random().int(u8) else @truncate(i / 7 % 251);

    for ([_]flate.Container{ .raw, .zlib, .gzip }) |container| {
        for ([_]usize{ 0, 1, 1000, data.len }) |len| {
            var want: std.Io.Writer.Allocating = try .initCapacity(a, 64);
            defer want.deinit();
            const window = try a.alloc(u8, flate.max_window_len);
            defer a.free(window);
            const theirs = try a.create(Compress);
            defer a.destroy(theirs);
            theirs.* = try .init(&want.writer, window, container, .level_6);
            try theirs.writer.writeAll(data[0..len]);
            try theirs.finish();

            var got: std.Io.Writer.Allocating = try .initCapacity(a, 64);
            defer got.deinit();
            const state = try a.create(DeflateState);
            defer a.destroy(state);
            // Whatever the memory held before must not matter.
            @memset(std.mem.asBytes(state), 0x5A);
            try state.start(&got.writer, container);
            try state.compressor.writer.writeAll(data[0..len]);
            try state.compressor.finish();

            try std.testing.expectEqualSlices(u8, want.written(), got.written());
        }
    }
}
