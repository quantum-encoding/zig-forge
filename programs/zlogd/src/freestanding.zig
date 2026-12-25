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
    _ = &zlog.Ingest.datagram;
    _ = &zlog.Ingest.kernel;
    _ = &zlog.Ingest.output;
    _ = &zlog.Ingest.tick;
    _ = &zlog.ingest.lastKernelSeq;
    _ = &zlog.time.parseUser;
    _ = &zlog.time.format;
    _ = &zlog.filter.Filter.matches;
    _ = &zlog.render.short;
    _ = &zlog.render.verbose;
    _ = &zlog.render.json;
}
