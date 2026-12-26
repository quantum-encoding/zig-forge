// Dual storage system for generated media
// Saves to both local directory and central media store

const std = @import("std");
const builtin = @import("builtin");
const fs = std.fs;
const Allocator = std.mem.Allocator;
const random = @import("../random.zig");

// Extern C file functions for Zig 0.16 compatibility
const FILE = std.c.FILE;
const SEEK_END: c_int = 2;
const SEEK_SET: c_int = 0;
extern "c" fn fseek(stream: *FILE, offset: c_long, whence: c_int) c_int;
extern "c" fn ftell(stream: *FILE) c_long;
extern "c" fn fread(ptr: [*]u8, size: usize, nmemb: usize, stream: *FILE) usize;

// Time functions
const time_t = i64;
const tm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
};
extern "c" fn time(timer: ?*time_t) time_t;
extern "c" fn localtime_r(timer: *const time_t, result: *tm) ?*tm;
const types = @import("types.zig");
const ImageResponse = types.ImageResponse;
const VideoResponse = types.VideoResponse;
const MusicResponse = types.MusicResponse;
const GeneratedMedia = types.GeneratedMedia;
const MediaFormat = types.MediaFormat;
const ImageProvider = types.ImageProvider;
const VideoProvider = types.VideoProvider;

/// Get environment variable (Zig 0.16 compatible)
fn getEnv(name: [*:0]const u8) ?[]const u8 {
    const ptr = std.c.getenv(name);
    if (ptr) |p| {
        return std.mem.span(p);
    }
    return null;
}

/// Storage configuration
pub const StorageConfig = struct {
    /// Central store path (defaults to ~/media_store)
    store_path: []const u8,
    /// Local output directory (defaults to current directory)
    local_path: []const u8 = ".",
    /// Whether to save to central store
    use_central_store: bool = true,
    /// Whether to save metadata.json
    save_metadata: bool = true,
};

/// Get the default media store path (~/.media_store or MEDIA_STORE_PATH)
pub fn getDefaultStorePath(allocator: Allocator) ![]const u8 {
    // Check environment variable first
    if (getEnv("MEDIA_STORE_PATH")) |path| {
        return allocator.dupe(u8, path);
    }

    // Fall back to ~/media_store
    if (getEnv("HOME")) |home| {
        return std.fmt.allocPrint(allocator, "{s}/media_store", .{home});
    }

    return allocator.dupe(u8, "media_store");
}

/// Get the platform-appropriate central store path using comptime OS detection.
/// Priority: MEDIA_STORE_PATH env > platform default > HOME/media_store > media_store
pub fn getPlatformStorePath(allocator: Allocator) ![]const u8 {
    // 1. Explicit env var (works on all platforms)
    if (getEnv("MEDIA_STORE_PATH")) |path| {
        return allocator.dupe(u8, path);
    }

    // 2. Platform-specific defaults
    switch (comptime builtin.os.tag) {
        .macos => {
            if (getEnv("HOME")) |home| {
                return std.fmt.allocPrint(allocator, "{s}/Library/Application Support/zig-ai", .{home});
            }
        },
        .linux => {
            if (getEnv("XDG_DATA_HOME")) |xdg| {
                return std.fmt.allocPrint(allocator, "{s}/zig-ai", .{xdg});
            }
            if (getEnv("HOME")) |home| {
                return std.fmt.allocPrint(allocator, "{s}/.local/share/zig-ai", .{home});
            }
        },
        .windows => {
            if (getEnv("APPDATA")) |appdata| {
                return std.fmt.allocPrint(allocator, "{s}/zig-ai", .{appdata});
            }
        },
        .ios, .tvos, .watchos => {
            // iOS apps MUST set media_store_path via FFI — no default in sandbox
            return error.NoPlatformDefault;
        },
        else => {},
    }

    // 3. Fallback
    if (getEnv("HOME")) |home| {
        return std.fmt.allocPrint(allocator, "{s}/media_store", .{home});
    }
    return allocator.dupe(u8, "media_store");
}

/// Resolved storage configuration with owned path strings.
pub const ResolvedStorageConfig = struct {
    config: StorageConfig,
    store_path_owned: []const u8,
    local_path_owned: []const u8,
};

/// Build a StorageConfig from all available inputs, in priority order:
///   local_path:  output_path > config.output_dir > "."
///   store_path:  config.media_store_path > getPlatformStorePath()
///   use_central_store: !config.disable_central_store
pub fn resolveStorageConfig(
    allocator: Allocator,
    config: types.MediaConfig,
    output_path: ?[]const u8,
) !ResolvedStorageConfig {
    // Resolve local output directory
    const local_path = if (output_path) |op|
        try allocator.dupe(u8, op)
    else if (config.output_dir) |od|
        try allocator.dupe(u8, od)
    else
        try allocator.dupe(u8, ".");

    // Resolve central store path
    const use_central = !config.disable_central_store;
    const store_path = if (config.media_store_path) |sp|
        try allocator.dupe(u8, sp)
    else if (use_central)
        getPlatformStorePath(allocator) catch try allocator.dupe(u8, "media_store")
    else
        try allocator.dupe(u8, "media_store");

    return .{
        .config = .{
            .store_path = store_path,
            .local_path = local_path,
            .use_central_store = use_central,
            .save_metadata = use_central,
        },
        .store_path_owned = store_path,
        .local_path_owned = local_path,
    };
}

/// Saves generated images, and names them in the response. What is in the user's folder counts:
/// the copy for the store is made too if it can be.
pub fn saveImages(allocator: Allocator, response: *ImageResponse, image_data: []const []const u8, format: MediaFormat, config: StorageConfig) !void {
    var saved = try Saved.init(allocator, "images", "image", response, image_data, format, config);
    defer saved.deinit();
    for (saved.media) |*m| {
        if (response.revised_prompt) |text| m.revised_prompt = try allocator.dupe(u8, text);
    }
    if (config.save_metadata) saved.writeMetadata(.{
        .job_id = response.job_id,
        .provider = @tagName(response.provider),
        .model = response.model_used,
        .timestamp = @as(i64, time(null)),
        .original_prompt = response.original_prompt,
        .revised_prompt = response.revised_prompt,
        .processing_time_ms = response.processing_time_ms,
        .image_count = image_data.len,
    });
    response.images = saved.take();
}

/// Save a single image (convenience function)
pub fn saveImage(allocator: Allocator, response: *ImageResponse, data: []const u8, format: MediaFormat, config: StorageConfig) !void {
    return saveImages(allocator, response, &.{data}, format, config);
}

/// Save a video to storage
pub fn saveVideo(allocator: Allocator, response: *VideoResponse, data: []const u8, format: MediaFormat, config: StorageConfig) !void {
    var saved = try Saved.init(allocator, "videos", "video", response, &.{data}, format, config);
    defer saved.deinit();
    if (config.save_metadata) saved.writeMetadata(.{
        .job_id = response.job_id,
        .provider = @tagName(response.provider),
        .model = response.model_used,
        .prompt = response.original_prompt,
        .processing_time_ms = response.processing_time_ms,
        .size_bytes = data.len,
    });
    response.videos = saved.take();
}

/// Save music/audio to storage
pub fn saveMusic(allocator: Allocator, response: *MusicResponse, data: []const u8, format: MediaFormat, config: StorageConfig) !void {
    var saved = try Saved.init(allocator, "music", "audio", response, &.{data}, format, config);
    defer saved.deinit();
    if (config.save_metadata) saved.writeMetadata(.{
        .job_id = response.job_id,
        .provider = @tagName(response.provider),
        .model = response.model_used,
        .prompt = response.original_prompt,
        .processing_time_ms = response.processing_time_ms,
        .size_bytes = data.len,
        .bpm = response.bpm,
    });
    response.tracks = saved.take();
}

const Saved = struct {
    allocator: Allocator,
    media: []GeneratedMedia,
    /// The job's folder in the store; null without one.
    store_dir: ?[]const u8,

    fn init(allocator: Allocator, kind: []const u8, name: []const u8, response: anytype, files: []const []const u8, format: MediaFormat, config: StorageConfig) !Saved {
        const base = try generateDescriptiveName(allocator, response.original_prompt);
        defer allocator.free(base);
        const dir = try std.fmt.allocPrint(allocator, "{s}/{s}/{t}/{s}", .{ config.store_path, kind, response.provider, response.job_id });
        defer allocator.free(dir);
        const has_store = config.use_central_store and if (ensureWritable(dir)) true else |_| false;
        if (config.use_central_store and !has_store) std.debug.print("Warning: no copy in the media store: {s}\n", .{dir});

        const media = try allocator.alloc(GeneratedMedia, files.len);
        var done: usize = 0;
        errdefer {
            for (media[0..done]) |*m| m.deinit();
            allocator.free(media);
        }
        for (files, media, 1..) |data, *m, n| {
            var number: [24]u8 = undefined;
            const suffix = if (files.len == 1) "" else try std.fmt.bufPrint(&number, "_{d:0>3}", .{n});
            const own = try allocator.dupe(u8, data);
            errdefer allocator.free(own);
            const file_name = try std.fmt.allocPrint(allocator, "{s}{s}.{s}", .{ base, suffix, format.getExtension() });
            defer allocator.free(file_name);
            const local_path = try writeNew(allocator, config.local_path, file_name, data);
            errdefer allocator.free(local_path);

            const copy = try std.fmt.allocPrint(allocator, "{s}/{s}{s}.{s}", .{ dir, name, suffix, format.getExtension() });
            defer allocator.free(copy);
            const copied = has_store and if (writeFile(copy, data)) true else |_| false;
            if (has_store and !copied) std.debug.print("Warning: no copy in the media store: {s}\n", .{copy});
            m.* = .{
                .data = own,
                .format = format,
                .local_path = local_path,
                .store_path = try allocator.dupe(u8, if (copied) copy else local_path),
                .revised_prompt = null,
                .allocator = allocator,
            };
            done = n;
        }
        return .{ .allocator = allocator, .media = media, .store_dir = if (has_store) try allocator.dupe(u8, dir) else null };
    }

    fn deinit(self: *Saved) void {
        for (self.media) |*m| m.deinit();
        self.allocator.free(self.media);
        if (self.store_dir) |d| self.allocator.free(d);
    }

    fn take(self: *Saved) []GeneratedMedia {
        defer self.media = &.{};
        return self.media;
    }

    fn writeMetadata(self: *const Saved, value: anytype) void {
        const dir = self.store_dir orelse return;
        writeJson(self.allocator, dir, value) catch |err| std.debug.print("Warning: no metadata.json in {s}: {t}\n", .{ dir, err });
    }

    fn writeJson(allocator: Allocator, dir: []const u8, value: anytype) !void {
        const path = try std.fmt.allocPrint(allocator, "{s}/metadata.json", .{dir});
        defer allocator.free(path);
        const json = try std.json.Stringify.valueAlloc(allocator, value, .{});
        defer allocator.free(json);
        try writeFile(path, json);
    }
};

/// Generate a descriptive filename from prompt + timestamp
/// Example: "cosmic_duck_20260205_143052"
pub fn generateDescriptiveName(allocator: Allocator, prompt: []const u8) ![]const u8 {
    // Get current time
    var time_buf: [20]u8 = undefined;
    const timestamp = getTimestampString(&time_buf);

    // Sanitize prompt: lowercase, replace spaces/special chars with underscore, truncate
    const max_prompt_len: usize = 40;
    var sanitized: [64]u8 = undefined;
    var j: usize = 0;
    var last_was_underscore = false;

    for (prompt) |c| {
        if (j >= max_prompt_len) break;

        if ((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9')) {
            sanitized[j] = c;
            j += 1;
            last_was_underscore = false;
        } else if (c >= 'A' and c <= 'Z') {
            // Convert to lowercase
            sanitized[j] = c + 32;
            j += 1;
            last_was_underscore = false;
        } else if (c == ' ' or c == '-' or c == '_' or c == '.' or c == ',') {
            // Replace with underscore, avoiding duplicates
            if (!last_was_underscore and j > 0) {
                sanitized[j] = '_';
                j += 1;
                last_was_underscore = true;
            }
        }
        // Skip other special characters
    }

    // Remove trailing underscore
    if (j > 0 and sanitized[j - 1] == '_') {
        j -= 1;
    }

    // Fallback if prompt was empty or all special chars
    if (j == 0) {
        return std.fmt.allocPrint(allocator, "generated_{s}", .{timestamp});
    }

    return std.fmt.allocPrint(allocator, "{s}_{s}", .{ sanitized[0..j], timestamp });
}

/// Get timestamp string in format YYYYMMDD_HHMMSS
fn getTimestampString(buf: *[20]u8) []const u8 {
    // Get current time via libc
    const now = time(null);
    var tm_result: tm = undefined;
    _ = localtime_r(&now, &tm_result);

    const year: u32 = @intCast(tm_result.tm_year + 1900);
    const month: u32 = @intCast(tm_result.tm_mon + 1);
    const day: u32 = @intCast(tm_result.tm_mday);
    const hour: u32 = @intCast(tm_result.tm_hour);
    const min: u32 = @intCast(tm_result.tm_min);
    const sec: u32 = @intCast(tm_result.tm_sec);

    const len = std.fmt.bufPrint(buf, "{d:0>4}{d:0>2}{d:0>2}_{d:0>2}{d:0>2}{d:0>2}", .{
        year, month, day, hour, min, sec,
    }) catch return "00000000_000000";

    return len;
}

/// Generate a unique job ID (UUID v4)
pub fn generateJobId(allocator: Allocator) ![]const u8 {
    var uuid_bytes: [16]u8 = undefined;
    try random.fill(&uuid_bytes);

    // Set version (4) and variant (RFC 4122)
    uuid_bytes[6] = (uuid_bytes[6] & 0x0f) | 0x40;
    uuid_bytes[8] = (uuid_bytes[8] & 0x3f) | 0x80;

    // Format as hex string
    return std.fmt.allocPrint(allocator, "{x:0>2}{x:0>2}{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{
        uuid_bytes[0],  uuid_bytes[1],  uuid_bytes[2],  uuid_bytes[3],
        uuid_bytes[4],  uuid_bytes[5],  uuid_bytes[6],  uuid_bytes[7],
        uuid_bytes[8],  uuid_bytes[9],  uuid_bytes[10], uuid_bytes[11],
        uuid_bytes[12], uuid_bytes[13], uuid_bytes[14], uuid_bytes[15],
    });
}

// ============================================================================
// File System Helpers
// ============================================================================

/// Ensure a directory exists (create recursively if necessary)
fn ensureDir(path: []const u8) !void {
    // Create directory tree by creating each component
    var buf: [4096]u8 = undefined;
    var i: usize = 0;

    // Find each path separator and create intermediate directories
    while (i < path.len) : (i += 1) {
        if (path[i] == '/' and i > 0) {
            const partial = std.fmt.bufPrintSentinel(&buf, "{s}", .{path[0..i]}, 0) catch return error.PathTooLong;
            _ = std.c.mkdir(partial, 0o755);
        }
    }

    // Create final directory
    const full = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return error.PathTooLong;
    _ = std.c.mkdir(full, 0o755);
}

/// Makes the folder if it isn't there, and fails if nothing can be written in it.
pub fn ensureWritable(path: []const u8) !void {
    try ensureDir(path);
    var buf: [4096]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return error.PathTooLong;
    if (std.c.access(path_z, std.c.W_OK | std.c.X_OK) != 0) return error.FileOpenFailed;
}

/// Write data to a file using C stdio
fn writeFile(path: []const u8, data: []const u8) !void {
    var path_buf: [4096]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path}, 0) catch return error.PathTooLong;

    const file = std.c.fopen(path_z, "wb") orelse return error.FileOpenFailed;
    const written = std.c.fwrite(data.ptr, 1, data.len, file);
    if (std.c.fclose(file) != 0 or written != data.len) return error.WriteError;
}

/// Writes a file that wasn't there: `name`, or with a number before its ending if that is
/// taken. A prompt and the second name it, and two requests can have both in common. Returns
/// the path; the caller owns it.
fn writeNew(allocator: Allocator, dir: []const u8, name: []const u8, data: []const u8) ![]const u8 {
    const ending = std.fs.path.extension(name);
    for (1..1000) |n| {
        const path = if (n == 1)
            try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dir, name }, 0)
        else
            try std.fmt.allocPrintSentinel(allocator, "{s}/{s}_{d}{s}", .{ dir, name[0 .. name.len - ending.len], n, ending }, 0);
        defer allocator.free(path);
        const fd = std.c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o644));
        if (fd < 0) {
            if (std.c.errno(fd) == .EXIST) continue;
            return error.FileOpenFailed;
        }
        var done: usize = 0;
        while (done < data.len) {
            const n_written = std.c.write(fd, data.ptr + done, data.len - done);
            if (n_written <= 0) break;
            done += @intCast(n_written);
        }
        if (std.c.close(fd) != 0 or done != data.len) return error.WriteError;
        return allocator.dupe(u8, path);
    }
    return error.FileOpenFailed;
}

/// Read data from a file
pub fn readFile(allocator: Allocator, path: []const u8) ![]u8 {
    var path_buf: [4096]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path}, 0) catch return error.PathTooLong;

    const file = std.c.fopen(path_z, "rb") orelse return error.FileOpenFailed;
    defer _ = std.c.fclose(file);

    // Get file size using extern functions
    _ = fseek(file, 0, SEEK_END);
    const size_long = ftell(file);
    if (size_long < 0) return error.FileSizeError;
    const size: usize = @intCast(size_long);
    _ = fseek(file, 0, SEEK_SET);

    // Check size limit
    if (size > 100 * 1024 * 1024) return error.FileTooLarge;

    // Allocate and read
    const buffer = try allocator.alloc(u8, size);
    errdefer allocator.free(buffer);

    const read = fread(buffer.ptr, 1, size, file);
    if (read != size) return error.ReadError;

    return buffer;
}

// ============================================================================
// Display Helpers
// ============================================================================

/// Format file size for display
pub fn formatSize(size: usize) struct { value: f64, unit: []const u8 } {
    if (size >= 1024 * 1024) {
        return .{ .value = @as(f64, @floatFromInt(size)) / (1024.0 * 1024.0), .unit = "MB" };
    } else if (size >= 1024) {
        return .{ .value = @as(f64, @floatFromInt(size)) / 1024.0, .unit = "KB" };
    } else {
        return .{ .value = @as(f64, @floatFromInt(size)), .unit = "B" };
    }
}

/// Print storage paths to stdout
pub fn printSavedPaths(response: *const ImageResponse, writer: anytype) !void {
    try writer.print("\n{s} Saved {d} image(s):\n", .{
        "\x1b[32m✓\x1b[0m", // Green checkmark
        response.images.len,
    });

    for (response.images) |img| {
        const size = formatSize(img.data.len);
        try writer.print("  → {s} ({d:.1} {s})\n", .{
            img.local_path,
            size.value,
            size.unit,
        });
    }
}

// ============================================================================
// Tests
// ============================================================================

test "generateJobId produces valid UUID format" {
    const allocator = std.testing.allocator;
    const id = try generateJobId(allocator);
    defer allocator.free(id);

    // UUID format: xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx (36 chars)
    try std.testing.expectEqual(@as(usize, 36), id.len);
    try std.testing.expectEqual(@as(u8, '-'), id[8]);
    try std.testing.expectEqual(@as(u8, '-'), id[13]);
    try std.testing.expectEqual(@as(u8, '-'), id[18]);
    try std.testing.expectEqual(@as(u8, '-'), id[23]);
}

test "a file that is there is kept" {
    const a = std.testing.allocator;
    const tmp = if (std.c.getenv("TMPDIR")) |t| std.mem.trimEnd(u8, std.mem.span(t), "/") else "/tmp";
    const name = try std.fmt.allocPrint(a, "zig-ai-new.{d}.png", .{std.c.getpid()});
    defer a.free(name);
    var paths: [2][]const u8 = undefined;
    for (&paths, [_][]const u8{ "one", "two" }) |*p, data| p.* = try writeNew(a, tmp, name, data);
    defer for (paths) |p| {
        const z = a.dupeSentinel(u8, p, 0) catch unreachable;
        _ = std.c.unlink(z);
        a.free(z);
        a.free(p);
    };
    try std.testing.expect(std.mem.endsWith(u8, paths[1], "_2.png"));
    for (paths, [_][]const u8{ "one", "two" }) |p, data| {
        const got = try readFile(a, p);
        defer a.free(got);
        try std.testing.expectEqualStrings(data, got);
    }
    try std.testing.expectError(error.FileOpenFailed, writeNew(a, "/nosuch", name, "x"));
}

test "formatSize" {
    const kb = formatSize(2048);
    try std.testing.expectEqual(@as(f64, 2.0), kb.value);
    try std.testing.expectEqualStrings("KB", kb.unit);

    const mb = formatSize(5 * 1024 * 1024);
    try std.testing.expectEqual(@as(f64, 5.0), mb.value);
    try std.testing.expectEqualStrings("MB", mb.unit);
}

test "getDefaultStorePath" {
    const allocator = std.testing.allocator;
    const path = try getDefaultStorePath(allocator);
    defer allocator.free(path);
    try std.testing.expect(path.len > 0);
}

test "getPlatformStorePath returns valid path" {
    const allocator = std.testing.allocator;
    const path = getPlatformStorePath(allocator) catch |err| {
        // On iOS or no HOME, may return NoPlatformDefault
        try std.testing.expect(err == error.NoPlatformDefault);
        return;
    };
    defer allocator.free(path);
    try std.testing.expect(path.len > 0);
}

test "resolveStorageConfig uses output_path override" {
    const allocator = std.testing.allocator;
    const config = types.MediaConfig{
        .media_store_path = "/custom/store",
        .output_dir = "/custom/output",
    };
    const resolved = try resolveStorageConfig(allocator, config, "/explicit/path");
    defer allocator.free(resolved.store_path_owned);
    defer allocator.free(resolved.local_path_owned);

    try std.testing.expectEqualStrings("/explicit/path", resolved.config.local_path);
    try std.testing.expectEqualStrings("/custom/store", resolved.config.store_path);
    try std.testing.expect(resolved.config.use_central_store);
}

test "resolveStorageConfig uses output_dir when no output_path" {
    const allocator = std.testing.allocator;
    const config = types.MediaConfig{
        .output_dir = "/photos",
    };
    const resolved = try resolveStorageConfig(allocator, config, null);
    defer allocator.free(resolved.store_path_owned);
    defer allocator.free(resolved.local_path_owned);

    try std.testing.expectEqualStrings("/photos", resolved.config.local_path);
}

test "resolveStorageConfig defaults to dot" {
    const allocator = std.testing.allocator;
    const config = types.MediaConfig{};
    const resolved = try resolveStorageConfig(allocator, config, null);
    defer allocator.free(resolved.store_path_owned);
    defer allocator.free(resolved.local_path_owned);

    try std.testing.expectEqualStrings(".", resolved.config.local_path);
    try std.testing.expect(resolved.config.use_central_store);
}

test "resolveStorageConfig disable_central_store" {
    const allocator = std.testing.allocator;
    const config = types.MediaConfig{
        .disable_central_store = true,
    };
    const resolved = try resolveStorageConfig(allocator, config, null);
    defer allocator.free(resolved.store_path_owned);
    defer allocator.free(resolved.local_path_owned);

    try std.testing.expect(!resolved.config.use_central_store);
    try std.testing.expect(!resolved.config.save_metadata);
}

test "what is saved for the user counts, with a store or without" {
    const a = std.testing.allocator;
    const tmp = if (std.c.getenv("TMPDIR")) |t| std.mem.trimEnd(u8, std.mem.span(t), "/") else "/tmp";
    const root = try std.fmt.allocPrint(a, "{s}/zig-ai-saved.{d}", .{ tmp, std.c.getpid() });
    defer a.free(root);
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root);
    const file = try std.fs.path.join(a, &.{ root, "file" });
    defer a.free(file);
    try writeFile(file, "");
    // Where metadata.json belongs is a folder.
    const taken = try std.fs.path.join(a, &.{ root, "music/lyria/job/metadata.json" });
    defer a.free(taken);
    try std.Io.Dir.cwd().createDirPath(io, taken);

    for ([_]struct { store: []const u8, local: []const u8, ok: bool }{
        .{ .store = root, .local = root, .ok = true },
        .{ .store = file, .local = root, .ok = true },
        .{ .store = root, .local = file, .ok = false },
    }) |c| {
        var response: MusicResponse = .{
            .job_id = try a.dupe(u8, "job"),
            .provider = .lyria,
            .original_prompt = try a.dupe(u8, "a song"),
            .tracks = &.{},
            .processing_time_ms = 1,
            .model_used = try a.dupe(u8, "m"),
            .allocator = a,
        };
        defer response.deinit();
        const config: StorageConfig = .{ .store_path = c.store, .local_path = c.local };
        if (!c.ok) {
            try std.testing.expectError(error.FileOpenFailed, saveMusic(a, &response, "data", .wav, config));
            continue;
        }
        try saveMusic(a, &response, "data", .wav, config);
        const text = try readFile(a, response.tracks[0].local_path);
        defer a.free(text);
        try std.testing.expectEqualStrings("data", text);
    }
}

test "the saved metadata has the prompt as it was given" {
    const a = std.testing.allocator;
    const odd = "a\"b\\c\nd";
    var buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&buf, "/tmp/zig_ai_storage_test_{d}", .{std.c.getpid()});
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root);
    const config: StorageConfig = .{ .store_path = root, .local_path = root };

    inline for (.{ .{ VideoResponse, saveVideo, "videos" }, .{ MusicResponse, saveMusic, "tracks" }, .{ ImageResponse, saveImage, "images" } }, 0..) |case, i| {
        var response: case[0] = undefined;
        response.job_id = try a.dupe(u8, "job");
        response.provider = @fromBackingInt(@intCast(0));
        response.original_prompt = try a.dupe(u8, odd);
        response.model_used = try a.dupe(u8, odd);
        response.processing_time_ms = 5;
        response.allocator = a;
        @field(response, case[2]) = &.{};
        if (@hasField(case[0], "bpm")) response.bpm = 90;
        if (@hasField(case[0], "revised_prompt")) response.revised_prompt = try a.dupe(u8, odd);
        defer response.deinit();
        try case[1](a, &response, "data", if (i == 2) .png else if (i == 1) .wav else .mp4, config);

        const saved = @field(response, case[2])[0].store_path;
        const path = try std.fs.path.join(a, &.{ std.fs.path.dirname(saved).?, "metadata.json" });
        defer a.free(path);
        const text = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 16));
        defer a.free(text);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, text, .{});
        defer parsed.deinit();
        const o = parsed.value.object;
        try std.testing.expectEqualStrings(odd, o.get("model").?.string);
        try std.testing.expectEqualStrings(odd, o.get(if (i == 2) "original_prompt" else "prompt").?.string);
        if (i == 1) try std.testing.expectEqual(90, o.get("bpm").?.integer);
        if (i == 2) try std.testing.expectEqualStrings(odd, o.get("revised_prompt").?.string);
        try std.testing.expectEqual(5, o.get("processing_time_ms").?.integer);
    }
}
