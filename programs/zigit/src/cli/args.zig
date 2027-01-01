// What a command says about arguments it cannot take.

const std = @import("std");
const Io = std.Io;

/// Say what is wrong with the command line, and end with git's exit status for that.
pub fn refuse(io: Io, comptime fmt: []const u8, args: anytype) noreturn {
    say(io, fmt, args);
    std.process.exit(129);
}

/// One line on stderr, cut short if it is longer than any sensible one.
pub fn say(io: Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    w.print(fmt, args) catch {};
    Io.File.stderr().writeStreamingAll(io, w.buffered()) catch {};
    Io.File.stderr().writeStreamingAll(io, "\n") catch {};
}
