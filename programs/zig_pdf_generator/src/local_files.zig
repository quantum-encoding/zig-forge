//! Reading files named by a document's JSON, and the switch that refuses it.
//!
//! Several fields take an image as base64, a `data:` URL or the path of a
//! local file. That suits an app rendering its own data. A server that renders
//! JSON it was sent should call `refuse` once at start: from then on no field,
//! however deep, opens, checks for or follows a link to a file. The switch is
//! for the whole process and cannot be undone, so nothing a document says can
//! turn it off.
//!
//! Every read of a path taken from JSON goes through `read`.

const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{
    /// The document names a local file and this process refuses them.
    LocalFileRefused,
    /// No such file, or not a regular file (a pipe or device would block).
    NotAFile,
    OutOfMemory,
};

const max_bytes = 32 * 1024 * 1024;

var refused: std.atomic.Value(bool) = .init(false);

/// Refuse local files for the rest of the process's life.
pub fn refuse() void {
    refused.store(true, .release);
}

pub fn areRefused() bool {
    return refused.load(.acquire);
}

/// The bytes of the regular file at `path`, up to 32 MiB. Caller frees.
pub fn read(allocator: std.mem.Allocator, path: []const u8) Error![]u8 {
    // Before anything touches the filesystem: not even a stat tells the
    // sender whether the path exists.
    if (areRefused()) return error.LocalFileRefused;
    // The freestanding WASM build has no filesystem to compile against.
    if (builtin.target.os.tag == .freestanding) return error.NotAFile;

    const io = std.Io.Threaded.global_single_threaded.io();
    const cwd = std.Io.Dir.cwd();
    // WASI hosts often stub these calls out, so only native builds ask.
    if (builtin.target.os.tag != .wasi) {
        const stat = cwd.statFile(io, path, .{}) catch return error.NotAFile;
        if (stat.kind != .file) return error.NotAFile;
    }
    return cwd.readFileAlloc(io, path, allocator, .limited(max_bytes)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.NotAFile,
    };
}

/// Undo `refuse` between tests; there is no such call outside them.
pub fn allowAgainForTest() void {
    if (!builtin.is_test) @compileError("refuse() is permanent outside tests");
    refused.store(false, .release);
}
