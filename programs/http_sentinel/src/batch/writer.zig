// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! Result writer - Write batch results to CSV (pure Zig — no libc)

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");

pub const OutputPathError = error{
    EmptyPath,
    InvalidPath,
    AbsolutePath,
    PathTraversal,
};

/// Path separators a component split must honour. On POSIX `\` is an
/// ordinary filename byte; `validateOutputPath` still refuses `..\` so a path
/// written for Windows cannot climb out either.
const separators = if (builtin.os.tag == .windows) "/\\" else "/";

/// An output path names a new file under the working directory: relative, no
/// `..` component (either separator), no NUL, and ending in a file name.
pub fn validateOutputPath(path: []const u8) OutputPathError!void {
    if (path.len == 0) return error.EmptyPath;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    if (path[0] == '/' or path[0] == '\\') return error.AbsolutePath;
    // `C:\x`, `C:/x` and drive-relative `C:x`.
    if (path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':') return error.AbsolutePath;

    var it = std.mem.tokenizeAny(u8, path, "/\\");
    var last: []const u8 = "";
    while (it.next()) |component| {
        if (std.mem.eql(u8, component, "..")) return error.PathTraversal;
        last = component;
    }
    const tail = path[path.len - 1];
    if (tail == '/' or tail == '\\' or last.len == 0 or std.mem.eql(u8, last, "."))
        return error.InvalidPath;
}

const Parent = struct {
    dir: std.Io.Dir,
    owned: bool,
    name: []const u8,

    fn close(self: *Parent, io: std.Io) void {
        if (self.owned) self.dir.close(io);
    }
};

/// Open the directory that holds `path`'s final component, walking from
/// `base` one component at a time with symlinks refused, so a link planted
/// anywhere along the path cannot move the write outside `base`.
fn openParentNoFollow(io: std.Io, base: std.Io.Dir, path: []const u8) !Parent {
    var parent: Parent = .{ .dir = base, .owned = false, .name = "" };
    errdefer parent.close(io);

    var it = std.mem.tokenizeAny(u8, path, separators);
    var name = it.next() orelse return error.EmptyPath;
    while (it.next()) |next| {
        if (!std.mem.eql(u8, name, ".")) {
            const sub = try parent.dir.openDir(io, name, .{ .follow_symlinks = false });
            parent.close(io);
            parent.dir = sub;
            parent.owned = true;
        }
        name = next;
    }
    parent.name = name;
    return parent;
}

/// Create `path` under `base` and write `data` to it. The final component is
/// created exclusively: an existing file, or a symlink in its place, is an
/// error rather than a target.
fn createNewFile(io: std.Io, base: std.Io.Dir, path: []const u8, data: []const u8) !void {
    var parent = try openParentNoFollow(io, base, path);
    defer parent.close(io);

    const file = try parent.dir.createFile(io, parent.name, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, data);
}

/// Check an output path before any work is done: valid shape, and nothing
/// already at the final component. The write itself re-checks both.
pub fn preflightOutputPath(io: std.Io, base: std.Io.Dir, path: []const u8) !void {
    try validateOutputPath(path);
    var parent = try openParentNoFollow(io, base, path);
    defer parent.close(io);
    if (parent.dir.statFile(io, parent.name, .{ .follow_symlinks = false })) |_| {
        return error.PathAlreadyExists;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    }
}

/// Write batch results to a new CSV file at `output_path`, relative to the
/// working directory.
pub fn writeResults(
    allocator: std.mem.Allocator,
    results: []types.BatchResult,
    output_path: []const u8,
    full_responses: bool,
) !void {
    var io_threaded: std.Io.Threaded = .init(allocator, .{});
    defer io_threaded.deinit();
    const io = io_threaded.io();

    try writeResultsIn(allocator, io, std.Io.Dir.cwd(), results, output_path, full_responses);
    std.debug.print("Results written to: {s}\n", .{output_path});
}

/// `writeResults` against an explicit base directory.
pub fn writeResultsIn(
    allocator: std.mem.Allocator,
    io: std.Io,
    base: std.Io.Dir,
    results: []types.BatchResult,
    output_path: []const u8,
    full_responses: bool,
) !void {
    try validateOutputPath(output_path);

    var csv: std.ArrayList(u8) = .empty;
    defer csv.deinit(allocator);

    try csv.appendSlice(allocator, "id,provider,prompt,response,input_tokens,output_tokens,cost,execution_time_ms,error\n");
    for (results) |*result| {
        const csv_line = try result.toCsv(allocator);
        defer allocator.free(csv_line);
        try csv.appendSlice(allocator, csv_line);
    }

    try createNewFile(io, base, output_path, csv.items);

    if (full_responses) {
        try writeFullResponses(allocator, io, base, results, output_path);
    }
}

/// Write each response to `<output_path>_responses/<id>_<provider>.txt`. The
/// directory must not already exist, so every file in it is from this run.
fn writeFullResponses(
    allocator: std.mem.Allocator,
    io: std.Io,
    base: std.Io.Dir,
    results: []types.BatchResult,
    output_path: []const u8,
) !void {
    const dir_name = try std.fmt.allocPrint(allocator, "{s}_responses", .{output_path});
    defer allocator.free(dir_name);
    try validateOutputPath(dir_name);

    var parent = try openParentNoFollow(io, base, dir_name);
    defer parent.close(io);

    try parent.dir.createDir(io, parent.name, .default_dir);
    var resp_dir = try parent.dir.openDir(io, parent.name, .{ .follow_symlinks = false });
    defer resp_dir.close(io);

    for (results) |*result| {
        const response = result.response orelse continue;
        const filename = try std.fmt.allocPrint(allocator, "{d}_{s}.txt", .{ result.id, @tagName(result.provider) });
        defer allocator.free(filename);
        try createNewFile(io, resp_dir, filename, response);
    }

    std.debug.print("Full responses written to: {s}/\n", .{dir_name});
}

/// Generate default output filename with timestamp
pub fn generateOutputFilename(allocator: std.mem.Allocator) ![]u8 {
    var io_threaded: std.Io.Threaded = .init(allocator, .{});
    defer io_threaded.deinit();
    const timestamp = std.Io.Timestamp.now(io_threaded.io(), .real).toSeconds();
    return try std.fmt.allocPrint(
        allocator,
        "batch_results_{d}.csv",
        .{timestamp},
    );
}

// ============================================================================
// Tests (H3 / L4). Fixtures live under $TMPDIR, see test_scratch.zig.
// ============================================================================

const Scratch = @import("../engine/test_scratch.zig").Scratch;

fn oneResult(allocator: std.mem.Allocator) !types.BatchResult {
    return .{
        .id = 1,
        .provider = .deepseek,
        .prompt = try allocator.dupe(u8, "p"),
        .response = try allocator.dupe(u8, "r"),
        .input_tokens = 1,
        .output_tokens = 1,
        .cost = 0,
        .execution_time_ms = 1,
        .error_message = null,
        .allocator = allocator,
    };
}

test "validateOutputPath: absolute, drive and UNC paths refused" {
    const cases = [_][]const u8{
        "/etc/cron.d/evil",
        "/tmp/out.csv",
        "\\\\server\\share\\out.csv",
        "\\Windows\\out.csv",
        "C:\\Windows\\out.csv",
        "C:/Windows/out.csv",
        "c:out.csv",
    };
    for (cases) |p| try std.testing.expectError(error.AbsolutePath, validateOutputPath(p));
}

test "validateOutputPath: .. components refused with either separator" {
    const cases = [_][]const u8{ "../out.csv", "a/../../out.csv", "a/..", "..\\out.csv", "a\\..\\..\\out.csv" };
    for (cases) |p| try std.testing.expectError(error.PathTraversal, validateOutputPath(p));
}

test "validateOutputPath: relative file names accepted, directories and NUL refused" {
    try validateOutputPath("out.csv");
    try validateOutputPath("./out.csv");
    try validateOutputPath("runs/2026/out.csv");
    try validateOutputPath("..out.csv");
    try std.testing.expectError(error.EmptyPath, validateOutputPath(""));
    try std.testing.expectError(error.InvalidPath, validateOutputPath("runs/"));
    try std.testing.expectError(error.InvalidPath, validateOutputPath("."));
    try std.testing.expectError(error.InvalidPath, validateOutputPath("out\x00.csv"));
}

test "writeResultsIn: relative path under the base directory is written" {
    const allocator = std.testing.allocator;
    var scratch = try Scratch.init(allocator, "writer-rel");
    defer scratch.deinit();
    const io = scratch.io;

    try scratch.dir.createDir(io, "runs", .default_dir);
    var r = try oneResult(allocator);
    defer r.deinit();
    var results = [_]types.BatchResult{r};

    try writeResultsIn(allocator, io, scratch.dir, &results, "runs/out.csv", false);

    const written = try scratch.dir.readFileAlloc(io, "runs/out.csv", allocator, std.Io.Limit.limited(1 << 16));
    defer allocator.free(written);
    try std.testing.expect(std.mem.startsWith(u8, written, "id,provider,prompt,"));
}

test "writeResultsIn: existing file is not overwritten" {
    const allocator = std.testing.allocator;
    var scratch = try Scratch.init(allocator, "writer-excl");
    defer scratch.deinit();
    const io = scratch.io;

    try scratch.dir.writeFile(io, .{ .sub_path = "out.csv", .data = "precious" });
    var r = try oneResult(allocator);
    defer r.deinit();
    var results = [_]types.BatchResult{r};

    try std.testing.expectError(
        error.PathAlreadyExists,
        writeResultsIn(allocator, io, scratch.dir, &results, "out.csv", false),
    );
    const kept = try scratch.dir.readFileAlloc(io, "out.csv", allocator, std.Io.Limit.limited(64));
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("precious", kept);
}

test "writeResultsIn: symlink as the output file is refused, its target untouched" {
    const allocator = std.testing.allocator;
    var scratch = try Scratch.init(allocator, "writer-link");
    defer scratch.deinit();
    const io = scratch.io;

    try scratch.dir.writeFile(io, .{ .sub_path = "victim", .data = "precious" });
    const victim_abs = try scratch.join("victim");
    defer allocator.free(victim_abs);
    try scratch.dir.symLink(io, victim_abs, "out.csv", .{});

    var r = try oneResult(allocator);
    defer r.deinit();
    var results = [_]types.BatchResult{r};

    try std.testing.expect(std.meta.isError(writeResultsIn(allocator, io, scratch.dir, &results, "out.csv", false)));
    const kept = try scratch.dir.readFileAlloc(io, "victim", allocator, std.Io.Limit.limited(64));
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("precious", kept);
}

test "writeResultsIn: symlinked parent directory is refused" {
    const allocator = std.testing.allocator;
    var scratch = try Scratch.init(allocator, "writer-dirlink");
    defer scratch.deinit();
    const io = scratch.io;

    // `elsewhere` stands in for a directory outside the base (e.g. /etc).
    try scratch.dir.createDir(io, "elsewhere", .default_dir);
    try scratch.dir.createDir(io, "base", .default_dir);
    const elsewhere_abs = try scratch.join("elsewhere");
    defer allocator.free(elsewhere_abs);
    var base = try scratch.dir.openDir(io, "base", .{});
    defer base.close(io);
    try base.symLink(io, elsewhere_abs, "runs", .{ .is_directory = true });

    var r = try oneResult(allocator);
    defer r.deinit();
    var results = [_]types.BatchResult{r};

    try std.testing.expect(std.meta.isError(writeResultsIn(allocator, io, base, &results, "runs/out.csv", false)));
    try std.testing.expectError(
        error.FileNotFound,
        scratch.dir.statFile(io, "elsewhere/out.csv", .{}),
    );
}

test "writeResultsIn: absolute output path refused before anything is written" {
    const allocator = std.testing.allocator;
    var scratch = try Scratch.init(allocator, "writer-abs");
    defer scratch.deinit();
    const io = scratch.io;

    const target = try scratch.join("abs-target.csv");
    defer allocator.free(target);
    var results = [_]types.BatchResult{};

    try std.testing.expectError(
        error.AbsolutePath,
        writeResultsIn(allocator, io, scratch.dir, &results, target, false),
    );
    try std.testing.expectError(error.FileNotFound, scratch.dir.statFile(io, "abs-target.csv", .{}));
}

test "preflightOutputPath: existing target reported before the batch runs" {
    const allocator = std.testing.allocator;
    var scratch = try Scratch.init(allocator, "writer-pre");
    defer scratch.deinit();
    const io = scratch.io;

    try preflightOutputPath(io, scratch.dir, "fresh.csv");
    try scratch.dir.writeFile(io, .{ .sub_path = "taken.csv", .data = "x" });
    try std.testing.expectError(error.PathAlreadyExists, preflightOutputPath(io, scratch.dir, "taken.csv"));
    try std.testing.expectError(error.AbsolutePath, preflightOutputPath(io, scratch.dir, "/etc/passwd"));
}
