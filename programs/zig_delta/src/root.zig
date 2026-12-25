//! Differences of files: patches between binary ones, the reading of bsdiff's, and the
//! three-way merge of texts. The core has no input or output of its own; memory comes from the caller's allocator.

const std = @import("std");

const zstd_module = @import("zstd");
/// For tools that take patches apart.
pub const zstd = zstd_module;
pub const format = @import("format.zig");
pub const Applier = @import("Applier.zig");
pub const Source = @import("Source.zig");
pub const Expected = Applier.Expected;
const encode = @import("encode.zig");
pub const DiffOptions = encode.Options;
pub const diff = encode.diff;
pub const Bsdiff = @import("Bsdiff.zig");
pub const Bzip2 = @import("Bzip2.zig");
/// Three-way merge of texts.
pub const text = @import("merge.zig");

/// The whole result, which is right when this returns.
pub fn applyAlloc(gpa: std.mem.Allocator, old: []const u8, patch: []const u8, options: Applier.Options) Applier.Error![]u8 {
    var a: Applier = try .init(gpa, .of(&old), options);
    defer a.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var from: usize = 0;
    while (true) {
        // Not as much at once as the header says, which may not be true.
        try out.ensureUnusedCapacity(gpa, 1);
        const s = try a.apply(patch[from..], out.unusedCapacitySlice());
        from += s.in;
        out.items.len += s.out;
        if (s.done) return out.toOwnedSlice(gpa);
        if (s.in == 0 and s.out == 0) try a.finish();
    }
}

test {
    _ = format;
    _ = @import("suffix.zig");
    _ = @import("match.zig");
    _ = Bzip2;
    _ = Source;
    _ = @import("delta_tests.zig");
    _ = @import("bsdiff_tests.zig");
    _ = @import("merge_tests.zig");
}
