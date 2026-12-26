// Results CSV writer for image batch processing
// Writes batch results to a CSV file after execution

const std = @import("std");
const types = @import("types.zig");

// C file functions for Zig 0.16 compatibility
const FILE = std.c.FILE;
extern "c" fn ferror(stream: *FILE) c_int;
extern "c" fn fflush(stream: *FILE) c_int;
const csv = @import("../../csv.zig");

/// Write batch results to a CSV file
pub fn writeResults(
    allocator: std.mem.Allocator,
    results: []types.ImageBatchResult,
    output_path: []const u8,
) !void {
    var path_buf: [4096]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{output_path}, 0) catch return error.PathTooLong;

    const file = std.c.fopen(path_z, "w") orelse return error.FileOpenFailed;
    defer _ = std.c.fclose(file);

    // Write header
    writeStr(file, "id,status,provider,prompt,image_paths,execution_time_ms,file_size_bytes,error\n");

    for (results) |*result| {
        const line = try resultToCsv(allocator, result);
        defer allocator.free(line);
        writeStr(file, line);
    }
    if (ferror(file) != 0 or fflush(file) != 0) return error.WriteError;

    std.debug.print("Results written to: {s}\n", .{output_path});
}

/// Generate default output filename with timestamp
pub fn generateOutputFilename(allocator: std.mem.Allocator) ![]u8 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    const timestamp = ts.sec;
    return try std.fmt.allocPrint(
        allocator,
        "image_batch_results_{d}.csv",
        .{timestamp},
    );
}

/// Convert a single result to a CSV line
fn resultToCsv(allocator: std.mem.Allocator, result: *const types.ImageBatchResult) ![]const u8 {
    const paths = try std.mem.join(allocator, ";", result.image_paths);
    defer allocator.free(paths);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "{d},{s},{s},", .{ result.id, result.status.toString(), if (result.provider) |p| @tagName(p) else "" });
    try csv.append(allocator, &out, result.prompt);
    try out.append(allocator, ',');
    try csv.append(allocator, &out, paths);
    try out.print(allocator, ",{d},{d},", .{ result.execution_time_ms, result.file_size_bytes });
    try csv.append(allocator, &out, result.error_message orelse "");
    try out.append(allocator, '\n');
    return out.toOwnedSlice(allocator);
}

fn writeStr(file: *FILE, s: []const u8) void {
    _ = std.c.fwrite(s.ptr, 1, s.len, file);
}

test "a long prompt has its row" {
    const a = std.testing.allocator;
    const prompt: [9000]u8 = @splat('p');
    var paths = [_][]const u8{ "a,b.png", "c.png" };
    const result: types.ImageBatchResult = .{ .id = 3, .prompt = &prompt, .status = .success, .image_paths = &paths, .allocator = a };
    const tmp = if (std.c.getenv("TMPDIR")) |t| std.mem.trimEnd(u8, std.mem.span(t), "/") else "/tmp";
    const path = try std.fmt.allocPrintSentinel(a, "{s}/zig-ai-results.{d}", .{ tmp, std.c.getpid() }, 0);
    defer a.free(path);
    var results = [_]types.ImageBatchResult{result};
    try writeResults(a, &results, path);
    defer _ = std.c.unlink(path);
    const text = try @import("../storage.zig").readFile(a, path);
    defer a.free(text);
    try std.testing.expect(std.mem.endsWith(u8, text, "p,\"a,b.png;c.png\",0,0,\n"));
    try std.testing.expect(text.len > 9000);
}
