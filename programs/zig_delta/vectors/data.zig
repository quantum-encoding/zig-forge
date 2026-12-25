//! Where the files are from: README.md.

pub const sqlite_old = @embedFile("sqlite.old");
pub const sqlite_new = @embedFile("sqlite.new");
/// What bsdiff 4.3 and tools/reference.py make of them. `short` is the start of the new one.
pub const short = sqlite_new[0..3000];
pub const sqlite_bsdiff = @embedFile("sqlite.bsdiff");
pub const from_tiny_bsdiff = @embedFile("from-tiny.bsdiff");
pub const to_tiny_bsdiff = @embedFile("to-tiny.bsdiff");
pub const sqlite_zdelta = @embedFile("sqlite.zdelta");
pub const from_empty_zdelta = @embedFile("from-empty.zdelta");
pub const to_empty_zdelta = @embedFile("to-empty.zdelta");

pub const Packed = struct { name: []const u8, data: []const u8, size: usize };
/// Decoded, they have the hashes of SHA256SUMS.
pub const bzip2 = [_]Packed{
    .{ .name = "runs", .data = @embedFile("runs.bz2"), .size = 270 * 269 / 2 + 1000 },
    .{ .name = "every", .data = @embedFile("every.bz2"), .size = 768 },
    .{ .name = "blocks", .data = @embedFile("blocks.bz2"), .size = 272000 },
    .{ .name = "nothing", .data = @embedFile("nothing.bz2"), .size = 0 },
};
pub const sums = @embedFile("SHA256SUMS");
pub const merges = @embedFile("merges.answers");
pub const idle_bsdiff = @embedFile("idle.bsdiff");
pub const too_idle_bsdiff = @embedFile("too-idle.bsdiff");
pub const copies_more_bsdiff = @embedFile("copies-more.bsdiff");
pub const adds_more_bsdiff = @embedFile("adds-more.bsdiff");
pub const too_long_bz2 = [_][]const u8{ @embedFile("too-long-run.bz2"), @embedFile("too-long.bz2") };
