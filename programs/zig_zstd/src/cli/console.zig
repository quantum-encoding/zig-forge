//! What the tool says, and to whom.

const std = @import("std");
const Io = std.Io;

pub var io: Io = undefined;
/// 0 says nothing, 1 only errors, 2 is normal, more is more.
pub var level: i32 = 2;
pub var progress: bool = false;

pub fn say(at: i32, comptime fmt: []const u8, args: anytype) void {
    if (level >= at) std.debug.print(fmt, args);
}

/// A file name as it can be shown: a terminal acts on control characters.
pub const Name = struct {
    text: []const u8,

    pub fn format(n: Name, w: *Io.Writer) Io.Writer.Error!void {
        for (n.text) |c| try w.writeByte(if (c < 32 or c == 127) '?' else c);
    }
};

pub fn name(text: []const u8) Name {
    return .{ .text = text };
}

/// The name in at least 20 columns.
pub fn wide(text: []const u8) std.fmt.Alt([]const u8, wideFormat) {
    return .{ .data = text };
}

fn wideFormat(text: []const u8, w: *Io.Writer) Io.Writer.Error!void {
    try name(text).format(w);
    for (@min(text.len, 20)..20) |_| try w.writeByte(' ');
}

/// A number of bytes, in units that suit it.
pub const Size = struct {
    v: f64,
    precision: usize,
    unit: []const u8,
    /// Columns of the number, and of the unit.
    width: usize = 6,
    unit_width: usize = 0,

    pub fn of(n: u64) Size {
        if (level > 3) return .{ .v = @floatFromInt(n), .precision = 0, .unit = " B" };
        const units = [_][]const u8{ " B", " KiB", " MiB", " GiB", " TiB", " PiB", " EiB" };
        const i = if (n == 0) 0 else std.math.log2_int(u64, n) / 10;
        const v = @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(@as(u64, 1) << @intCast(i * 10)));
        return .{
            .v = v,
            .unit = units[i],
            .precision = if (v >= 100 or i == 0) 0 else if (v >= 10) 1 else if (v > 1) 2 else 3,
        };
    }

    pub fn in(s: Size, width: usize, unit_width: usize) Size {
        var x = s;
        x.width = width;
        x.unit_width = unit_width;
        return x;
    }

    pub fn format(s: Size, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{[v]d:>[width].[precision]}", .{ .v = s.v, .width = s.width, .precision = s.precision });
        for (@min(s.unit.len, s.unit_width)..s.unit_width) |_| try w.writeByte(' ');
        try w.writeAll(s.unit);
    }
};

pub fn clearProgress() void {
    if (progress and level >= 2) std.debug.print("\r{s: <79}\r", .{""});
}

/// Ask on the terminal. Anything but y or Y is a no.
pub fn confirm(prompt: []const u8, no: []const u8, stdin_is_input: bool) bool {
    if (stdin_is_input) {
        std.debug.print("stdin is an input - not proceeding.\n", .{});
        return false;
    }
    std.debug.print("{s}", .{prompt});
    var first: ?u8 = null;
    var b: [1]u8 = undefined;
    while (true) {
        const n = Io.File.stdin().readStreaming(io, &.{&b}) catch break;
        if (n == 0) continue;
        if (first == null) first = b[0];
        if (b[0] == '\n') break;
    }
    if (first == 'y' or first == 'Y') return true;
    std.debug.print("{s} \n", .{no});
    return false;
}

/// The system's words for an error.
pub fn reason(e: anyerror) []const u8 {
    return switch (e) {
        error.FileNotFound => "No such file or directory",
        error.AccessDenied, error.PermissionDenied => "Permission denied",
        error.IsDir => "Is a directory",
        error.NotDir => "Not a directory",
        error.PathAlreadyExists => "File exists",
        error.NoSpaceLeft, error.DiskQuota => "No space left on device",
        error.ReadOnlyFileSystem => "Read-only file system",
        error.NameTooLong => "File name too long",
        error.SymLinkLoop => "Too many levels of symbolic links",
        error.InputOutput => "Input/output error",
        error.FileTooBig => "File too large",
        error.OutOfMemory => "Cannot allocate memory",
        else => @errorName(e),
    };
}
