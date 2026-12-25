//! Forces analysis of the core's entry points for the freestanding targets (build.zig).
const zlog = @import("root.zig");

comptime {
    _ = &zlog.Log.open;
    _ = &zlog.Log.append;
    _ = &zlog.Log.sync;
    _ = &zlog.SegmentReader.open;
    _ = &zlog.SegmentReader.next;
    _ = &zlog.entry.View.decode;
    _ = &zlog.entry.Builder.finish;
}
