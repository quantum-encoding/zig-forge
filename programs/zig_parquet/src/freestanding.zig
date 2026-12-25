//! All of the library behind one function, to compile it where there is no operating system.

const std = @import("std");
const parquet = @import("root.zig");

pub const panic = std.debug.no_panic;

fn rows(gpa: std.mem.Allocator, in: []const u8, w: *std.Io.Writer) !void {
    const source: parquet.Source = .memory(in);
    var file: parquet.File = try .open(gpa, &source, .{});
    defer file.deinit();
    for (0..file.meta.row_groups.len) |g| {
        var r: parquet.Rows = try .init(gpa, &file, g, null, .{});
        defer r.deinit();
        while (try r.next(w)) try w.writeByte('\n');
    }
}

fn copy(gpa: std.mem.Allocator, in: []const u8, w: *std.Io.Writer) !void {
    const source: parquet.Source = .memory(in);
    var file: parquet.File = try .open(gpa, &source, .{});
    defer file.deinit();
    var out: parquet.Writer = try .init(gpa, w, file.meta.schema, .{});
    defer out.deinit();
    for (0..file.meta.row_groups.len) |g| {
        try out.appendGroup(&file, g, .{});
        try out.endGroup();
    }
    try out.finish(null);
}

fn copyArrow(gpa: std.mem.Allocator, in: []const u8, w: *std.Io.Writer) !void {
    var reader: std.Io.Reader = .fixed(in);
    var stream: parquet.ipc.Stream = try .init(gpa, &reader, .{});
    defer stream.deinit();
    var out: parquet.ipc.Writer = try .init(gpa, w, stream.schema(), .{ .format = .file, .codec = .zstd });
    defer out.deinit();
    while (try stream.next()) |b| try out.batch(&b);
    try out.finish();
    // And from the file that this has made.
    const source: parquet.Source = .memory(w.buffered());
    var file: parquet.ipc.File = try .open(gpa, &source, .{});
    defer file.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..file.batches.len) |i| _ = try file.batch(arena.allocator(), i);
}

export fn arrow_copy(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, memory: [*]u8, memory_len: usize) usize {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..memory_len]);
    var w: std.Io.Writer = .fixed(out[0..out_len]);
    copyArrow(fixed.allocator(), in[0..in_len], &w) catch return 0;
    return w.end;
}

export fn parquet_copy(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, memory: [*]u8, memory_len: usize) usize {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..memory_len]);
    var w: std.Io.Writer = .fixed(out[0..out_len]);
    copy(fixed.allocator(), in[0..in_len], &w) catch return 0;
    return w.end;
}

export fn parquet_rows(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, memory: [*]u8, memory_len: usize) usize {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..memory_len]);
    var w: std.Io.Writer = .fixed(out[0..out_len]);
    rows(fixed.allocator(), in[0..in_len], &w) catch return 0;
    return w.end;
}
