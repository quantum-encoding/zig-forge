//! Written by tools/make-vectors.py.

pub const Hostile = struct { name: []const u8, reader: []const u8, bytes: []const u8 };

pub const gnu_tar = @embedFile("vectors/gnu.tar");
pub const globs = @embedFile("vectors/glob.txt");
pub const rfc8032 = @embedFile("vectors/rfc8032.txt");
pub const openssl_root = @embedFile("vectors/openssl-root.json");
pub const ext4_fs = @embedFile("vectors/ext4.fs");
pub const ext4_files = @embedFile("vectors/ext4.txt");
pub const ext2_fs = @embedFile("vectors/ext2.fs");
pub const ext2_files = @embedFile("vectors/ext2.txt");

/// What tar.Reader alone must say of each; the package reader refuses all of them.
pub const hostile = [_]Hostile{
    .{ .name = "absolute", .reader = "UnsafePath", .bytes = @embedFile("vectors/hostile/absolute.tar") },
    .{ .name = "dotdot", .reader = "UnsafePath", .bytes = @embedFile("vectors/hostile/dotdot.tar") },
    .{ .name = "dotdot-inside", .reader = "UnsafePath", .bytes = @embedFile("vectors/hostile/dotdot-inside.tar") },
    .{ .name = "dot", .reader = "UnsafePath", .bytes = @embedFile("vectors/hostile/dot.tar") },
    .{ .name = "empty-part", .reader = "UnsafePath", .bytes = @embedFile("vectors/hostile/empty-part.tar") },
    .{ .name = "backslash", .reader = "UnsafePath", .bytes = @embedFile("vectors/hostile/backslash.tar") },
    .{ .name = "control", .reader = "UnsafePath", .bytes = @embedFile("vectors/hostile/control.tar") },
    .{ .name = "newline", .reader = "UnsafePath", .bytes = @embedFile("vectors/hostile/newline.tar") },
    .{ .name = "control-two-bytes", .reader = "UnsafePath", .bytes = @embedFile("vectors/hostile/control-two-bytes.tar") },
    .{ .name = "link-absolute", .reader = "UnsafePath", .bytes = @embedFile("vectors/hostile/link-absolute.tar") },
    .{ .name = "link-dotdot", .reader = "UnsafePath", .bytes = @embedFile("vectors/hostile/link-dotdot.tar") },
    .{ .name = "link-dotdot-deep", .reader = "UnsafePath", .bytes = @embedFile("vectors/hostile/link-dotdot-deep.tar") },
    .{ .name = "link-climbs-behind-a-name", .reader = "UnsafePath", .bytes = @embedFile("vectors/hostile/link-climbs-behind-a-name.tar") },
    .{ .name = "link-empty", .reader = "UnsafePath", .bytes = @embedFile("vectors/hostile/link-empty.tar") },
    .{ .name = "link-loop-climb", .reader = "UnsafePath", .bytes = @embedFile("vectors/hostile/link-loop-climb.tar") },
    .{ .name = "link-climbs-through-link", .reader = "UnsafePath", .bytes = @embedFile("vectors/hostile/link-climbs-through-link.tar") },
    .{ .name = "write-through-link", .reader = "ok", .bytes = @embedFile("vectors/hostile/write-through-link.tar") },
    .{ .name = "write-below-file", .reader = "ok", .bytes = @embedFile("vectors/hostile/write-below-file.tar") },
    .{ .name = "hard-link", .reader = "Unsupported", .bytes = @embedFile("vectors/hostile/hard-link.tar") },
    .{ .name = "char-device", .reader = "Unsupported", .bytes = @embedFile("vectors/hostile/char-device.tar") },
    .{ .name = "block-device", .reader = "Unsupported", .bytes = @embedFile("vectors/hostile/block-device.tar") },
    .{ .name = "fifo", .reader = "Unsupported", .bytes = @embedFile("vectors/hostile/fifo.tar") },
    .{ .name = "contiguous", .reader = "Unsupported", .bytes = @embedFile("vectors/hostile/contiguous.tar") },
    .{ .name = "old-type", .reader = "Unsupported", .bytes = @embedFile("vectors/hostile/old-type.tar") },
    .{ .name = "device-numbers", .reader = "BadHeader", .bytes = @embedFile("vectors/hostile/device-numbers.tar") },
    .{ .name = "setuid", .reader = "Unsupported", .bytes = @embedFile("vectors/hostile/setuid.tar") },
    .{ .name = "gnu-magic", .reader = "Unsupported", .bytes = @embedFile("vectors/hostile/gnu-magic.tar") },
    .{ .name = "gnu-long-name", .reader = "Unsupported", .bytes = @embedFile("vectors/hostile/gnu-long-name.tar") },
    .{ .name = "pax-path", .reader = "Unsupported", .bytes = @embedFile("vectors/hostile/pax-path.tar") },
    .{ .name = "pax-global", .reader = "Unsupported", .bytes = @embedFile("vectors/hostile/pax-global.tar") },
    .{ .name = "bad-checksum", .reader = "BadHeader", .bytes = @embedFile("vectors/hostile/bad-checksum.tar") },
    .{ .name = "base256-size", .reader = "BadHeader", .bytes = @embedFile("vectors/hostile/base256-size.tar") },
    .{ .name = "negative-size", .reader = "BadHeader", .bytes = @embedFile("vectors/hostile/negative-size.tar") },
    .{ .name = "minus-size", .reader = "BadHeader", .bytes = @embedFile("vectors/hostile/minus-size.tar") },
    .{ .name = "huge-size", .reader = "Unsupported", .bytes = @embedFile("vectors/hostile/huge-size.tar") },
    .{ .name = "name-behind-nul", .reader = "BadHeader", .bytes = @embedFile("vectors/hostile/name-behind-nul.tar") },
    .{ .name = "bytes-behind-header", .reader = "BadHeader", .bytes = @embedFile("vectors/hostile/bytes-behind-header.tar") },
    .{ .name = "padding", .reader = "BadHeader", .bytes = @embedFile("vectors/hostile/padding.tar") },
    .{ .name = "link-with-size", .reader = "BadHeader", .bytes = @embedFile("vectors/hostile/link-with-size.tar") },
    .{ .name = "file-with-target", .reader = "BadHeader", .bytes = @embedFile("vectors/hostile/file-with-target.tar") },
    .{ .name = "not-utf8", .reader = "UnsafePath", .bytes = @embedFile("vectors/hostile/not-utf8.tar") },
    .{ .name = "cut-in-content", .reader = "Truncated", .bytes = @embedFile("vectors/hostile/cut-in-content.tar") },
    .{ .name = "cut-in-header", .reader = "Truncated", .bytes = @embedFile("vectors/hostile/cut-in-header.tar") },
    .{ .name = "no-end", .reader = "Truncated", .bytes = @embedFile("vectors/hostile/no-end.tar") },
    .{ .name = "half-end", .reader = "Truncated", .bytes = @embedFile("vectors/hostile/half-end.tar") },
    .{ .name = "trailing-byte", .reader = "TrailingData", .bytes = @embedFile("vectors/hostile/trailing-byte.tar") },
    .{ .name = "trailing-archive", .reader = "TrailingData", .bytes = @embedFile("vectors/hostile/trailing-archive.tar") },
    .{ .name = "one-zero-block", .reader = "BadHeader", .bytes = @embedFile("vectors/hostile/one-zero-block.tar") },
    .{ .name = "not-in-manifest", .reader = "ok", .bytes = @embedFile("vectors/hostile/not-in-manifest.tar") },
    .{ .name = "missing", .reader = "ok", .bytes = @embedFile("vectors/hostile/missing.tar") },
    .{ .name = "twice", .reader = "ok", .bytes = @embedFile("vectors/hostile/twice.tar") },
    .{ .name = "twice-in-manifest", .reader = "ok", .bytes = @embedFile("vectors/hostile/twice-in-manifest.tar") },
    .{ .name = "other-order", .reader = "ok", .bytes = @embedFile("vectors/hostile/other-order.tar") },
    .{ .name = "unsorted-manifest", .reader = "ok", .bytes = @embedFile("vectors/hostile/unsorted-manifest.tar") },
    .{ .name = "other-content", .reader = "ok", .bytes = @embedFile("vectors/hostile/other-content.tar") },
    .{ .name = "other-mode", .reader = "ok", .bytes = @embedFile("vectors/hostile/other-mode.tar") },
    .{ .name = "other-target", .reader = "ok", .bytes = @embedFile("vectors/hostile/other-target.tar") },
    .{ .name = "other-kind", .reader = "ok", .bytes = @embedFile("vectors/hostile/other-kind.tar") },
    .{ .name = "no-parent", .reader = "ok", .bytes = @embedFile("vectors/hostile/no-parent.tar") },
    .{ .name = "replaces-manifest", .reader = "ok", .bytes = @embedFile("vectors/hostile/replaces-manifest.tar") },
    .{ .name = "manifest-not-first", .reader = "ok", .bytes = @embedFile("vectors/hostile/manifest-not-first.tar") },
    .{ .name = "no-manifest", .reader = "ok", .bytes = @embedFile("vectors/hostile/no-manifest.tar") },
    .{ .name = "empty", .reader = "Truncated", .bytes = @embedFile("vectors/hostile/empty.tar") },
    .{ .name = "only-end", .reader = "ok", .bytes = @embedFile("vectors/hostile/only-end.tar") },
};
