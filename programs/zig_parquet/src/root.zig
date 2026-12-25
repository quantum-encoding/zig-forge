//! Reading and writing of Apache Parquet files. There is no input or output here, no clock and no
//! operating system: memory comes from the caller's allocator, and bytes from a `Source`.

pub const format = @import("format.zig");
pub const File = @import("File.zig");
pub const Source = @import("Source.zig");
pub const Schema = @import("Schema.zig");
pub const Column = @import("Column.zig");
pub const Rows = @import("Rows.zig");
pub const Bounds = @import("bounds.zig").Bounds;
pub const Bloom = @import("Bloom.zig");
pub const Pages = @import("Pages.zig");
pub const Writer = @import("Writer.zig");
pub const arrow = @import("arrow.zig");
pub const ipc = @import("ipc.zig");
pub const value = @import("value.zig");
pub const thrift = @import("thrift.zig");
pub const snappy = @import("snappy.zig");
pub const lz4 = @import("lz4.zig");

test {
    _ = @import("codec.zig");
    _ = @import("copy.zig");
    _ = snappy;
    _ = lz4;
    _ = @import("bits.zig");
    _ = @import("hybrid.zig");
    _ = @import("encode.zig");
    _ = @import("compress.zig");
    _ = @import("IpcWriter.zig");
    _ = @import("delta.zig");
    _ = @import("alp.zig");
    _ = @import("flat.zig");
    _ = Schema;
    _ = File;
    _ = Source;
    _ = value;
    _ = thrift;
    _ = @import("page_tests.zig");
    _ = Bloom;
    _ = Writer;
    _ = arrow;
    _ = ipc;
    _ = Pages;
    _ = @import("bounds.zig");
}
