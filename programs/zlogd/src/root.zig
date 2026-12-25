//! The log's core: no OS calls, no libc, no allocation. The caller supplies storage, clock and
//! randomness. The std file layer is `std_storage.zig`, the Linux daemon `zlogd.zig`, the reader
//! program `zlog.zig`.
pub const entry = @import("entry.zig");
pub const format = @import("format.zig");
pub const storage = @import("storage.zig");
pub const reader = @import("reader.zig");
pub const log = @import("log.zig");
pub const verify = @import("verify.zig");

pub const Log = log.Log;
pub const Storage = storage.Storage;
pub const SegmentReader = reader.SegmentReader;

test {
    _ = entry;
    _ = format;
}
