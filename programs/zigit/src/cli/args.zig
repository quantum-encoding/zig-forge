// What a command says about arguments it cannot take.

const std = @import("std");
const Io = std.Io;

/// Say what is wrong with the command line, and end with git's exit status for that.
pub fn refuse(io: Io, comptime fmt: []const u8, args: anytype) noreturn {
    say(io, fmt, args);
    std.process.exit(129);
}

/// `name` is a commit's, and stands where a path may too, with no `--` to tell. If there is a file
/// or a folder of that name as well, nothing is guessed: as git, in its words and with its status.
pub fn onlyACommit(io: Io, name: []const u8) void {
    _ = Io.Dir.cwd().statFile(io, name, .{ .follow_symlinks = false }) catch return;
    say(io, "fatal: ambiguous argument '{s}': both revision and filename\n" ++
        "Use '--' to separate paths from revisions, like this:\n" ++
        "'zigit <command> [<revision>...] -- [<file>...]'", .{name});
    std.process.exit(128);
}

/// One line on stderr, cut short if it is longer than any sensible one.
pub fn say(io: Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    w.print(fmt, args) catch {};
    Io.File.stderr().writeStreamingAll(io, w.buffered()) catch {};
    Io.File.stderr().writeStreamingAll(io, "\n") catch {};
}
