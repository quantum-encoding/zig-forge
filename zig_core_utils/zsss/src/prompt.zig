//! Asking for a password on the terminal, without showing it.

const std = @import("std");
const builtin = @import("builtin");
const Watch = @import("interrupt.zig").Watch;

pub const max_len = 1024;
pub const Error = error{ NoTerminal, TooLong, Canceled, NotText };

/// Ask "`what``again`: " and return what is typed, held in `buf`. The terminal
/// itself is used, so it works while standard input is something else.
pub fn ask(what: []const u8, again: []const u8, buf: *[max_len]u8) Error![]const u8 {
    // Ended by a signal, the program would leave the terminal without echo.
    const watch: Watch = .start();
    defer watch.stop();
    var terminal = try Terminal.open();
    defer terminal.close();
    std.debug.print("{s}{s}: ", .{ what, again });
    defer std.debug.print("\n", .{});
    var line: Line = .{ .buf = buf };
    while (true) if (try line.take(try terminal.read(&watch))) |text| return text;
}

/// A line being typed, with the keys a terminal would have handled.
const Line = struct {
    buf: *[max_len]u8,
    len: usize = 0,

    fn take(line: *Line, key: u8) Error!?[]const u8 {
        switch (key) {
            '\r', '\n' => return line.buf[0..line.len],
            3, 4 => return error.Canceled, // ^C, ^D
            8, 127 => {
                // Back over one character, which in UTF-8 may be several bytes.
                while (line.len > 0) {
                    line.len -= 1;
                    if (line.buf[line.len] & 0xC0 != 0x80) break;
                }
            },
            21 => line.len = 0, // ^U
            // An arrow key, for one, sends several: they would go in unseen.
            0...2, 5...7, 9, 11, 12, 14...20, 22...31 => return error.NotText,
            else => {
                if (line.len == max_len) return error.TooLong;
                line.buf[line.len] = key;
                line.len += 1;
            },
        }
        return null;
    }
};

const Terminal = if (builtin.os.tag == .windows) WindowsTerminal else PosixTerminal;

const PosixTerminal = struct {
    fd: std.c.fd_t,
    before: std.posix.termios,

    fn open() Error!PosixTerminal {
        const fd = std.c.open("/dev/tty", .{ .ACCMODE = .RDWR }, @as(std.c.mode_t, 0));
        if (fd < 0) return error.NoTerminal;
        errdefer _ = std.c.close(fd);
        const before = std.posix.tcgetattr(fd) catch return error.NoTerminal;
        var quiet = before;
        quiet.lflag.ECHO = false;
        // Keys arrive one by one, ^C among them: a signal would end the program
        // and leave the terminal silent.
        quiet.lflag.ICANON = false;
        quiet.lflag.ISIG = false;
        std.posix.tcsetattr(fd, .FLUSH, quiet) catch return error.NoTerminal;
        return .{ .fd = fd, .before = before };
    }

    fn close(t: *PosixTerminal) void {
        std.posix.tcsetattr(t.fd, .FLUSH, t.before) catch {};
        _ = std.c.close(t.fd);
    }

    fn read(t: *PosixTerminal, watch: *const Watch) Error!u8 {
        var key: [1]u8 = undefined;
        while (true) {
            if (watch.seen()) return error.Canceled;
            const n = std.c.read(t.fd, &key, 1);
            if (n == 1) return key[0];
            if (n < 0 and std.c.errno(n) == .INTR) continue;
            return error.Canceled;
        }
    }
};

const WindowsTerminal = struct {
    handle: *anyopaque,
    before: u32,
    /// The rest of a character's UTF-8 bytes.
    bytes: [4]u8 = undefined,
    at: u3 = 0,
    end: u3 = 0,

    extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?*anyopaque) callconv(.winapi) usize;
    extern "kernel32" fn CloseHandle(*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn GetConsoleMode(*anyopaque, *u32) callconv(.winapi) i32;
    extern "kernel32" fn SetConsoleMode(*anyopaque, u32) callconv(.winapi) i32;
    extern "kernel32" fn ReadConsoleW(*anyopaque, [*]u16, u32, *u32, ?*anyopaque) callconv(.winapi) i32;

    fn open() Error!WindowsTerminal {
        const read_write = 0xC000_0000;
        const share_both = 3;
        const open_existing = 3;
        const raw = CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("CONIN$"), read_write, share_both, null, open_existing, 0, null);
        if (raw == std.math.maxInt(usize)) return error.NoTerminal;
        const handle: *anyopaque = @ptrFromInt(raw);
        errdefer _ = CloseHandle(handle);
        var before: u32 = 0;
        if (GetConsoleMode(handle, &before) == 0) return error.NoTerminal;
        // Without ENABLE_PROCESSED_INPUT, ENABLE_LINE_INPUT and ENABLE_ECHO_INPUT.
        if (SetConsoleMode(handle, before & ~@as(u32, 7)) == 0) return error.NoTerminal;
        return .{ .handle = handle, .before = before };
    }

    fn close(t: *WindowsTerminal) void {
        _ = SetConsoleMode(t.handle, t.before);
        _ = CloseHandle(t.handle);
    }

    /// UTF-8, whatever the console's code page: the password must be the same bytes
    /// as on another system.
    fn read(t: *WindowsTerminal, watch: *const Watch) Error!u8 {
        if (t.at == t.end) {
            var units: [2]u16 = undefined;
            units[0] = try t.unit(watch);
            const code: u21 = if (std.unicode.utf16IsHighSurrogate(units[0])) both: {
                units[1] = try t.unit(watch);
                break :both std.unicode.utf16DecodeSurrogatePair(&units) catch return error.NotText;
            } else units[0];
            t.end = std.unicode.utf8Encode(code, &t.bytes) catch return error.NotText;
            t.at = 0;
        }
        defer t.at += 1;
        return t.bytes[t.at];
    }

    fn unit(t: *WindowsTerminal, watch: *const Watch) Error!u16 {
        var out: [1]u16 = undefined;
        var n: u32 = 0;
        if (ReadConsoleW(t.handle, &out, 1, &n, null) == 0 or n == 0 or watch.seen()) return error.Canceled;
        return out[0];
    }
};

test "a typed line: corrections, cancelling, and a limit" {
    var buf: [max_len]u8 = undefined;
    const typed = struct {
        fn typed(b: *[max_len]u8, keys: []const u8) Error!?[]const u8 {
            var line: Line = .{ .buf = b };
            for (keys) |k| if (try line.take(k)) |text| return text;
            return null;
        }
    }.typed;
    for ([_][2][]const u8{
        .{ "secret\r", "secret" },
        .{ "secx\x7fret\n", "secret" },
        .{ "caf\u{e9}\x7fe\n", "cafe" },
        .{ "\x7f\x7fa\n", "a" },
        .{ "wrong\x15right\n", "right" },
        .{ "\n", "" },
    }) |case| try std.testing.expectEqualStrings(case[1], (try typed(&buf, case[0])).?);
    try std.testing.expectEqual(null, try typed(&buf, "not done"));
    try std.testing.expectError(error.Canceled, typed(&buf, "abc\x03"));
    try std.testing.expectError(error.NotText, typed(&buf, "ab\x1b[Dc\r"));
    try std.testing.expectError(error.NotText, typed(&buf, "ab\tc\r"));
    const long: [max_len + 1]u8 = @splat('a');
    try std.testing.expectError(error.TooLong, typed(&buf, &long));
}
