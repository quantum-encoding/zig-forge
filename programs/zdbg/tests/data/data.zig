//! The programs of tools/fixtures.py and LLVM 21's answers about them.

pub const Program = struct {
    name: []const u8,
    file: []const u8,
    /// Where the debugging information is, if not in `file`.
    debug: ?[]const u8 = null,
    lines: []const u8,
    rows: []const u8 = "",
};

fn elf(comptime name: []const u8) Program {
    return .{ .name = name, .file = @embedFile(name), .lines = @embedFile(name ++ ".lines.txt"), .rows = @embedFile(name ++ ".rows.txt") };
}

fn mac(comptime name: []const u8) Program {
    return .{ .name = name, .file = @embedFile(name), .debug = @embedFile(name ++ ".dwarf"), .lines = @embedFile(name ++ ".lines.txt") };
}

pub const programs = [_]Program{ elf("gcc4"), elf("gcc4-zstd"), elf("gcc5-wide"), elf("clang2"), elf("clang5"), elf("arm5"), elf("cpp5-zlib"), mac("mac-arm64"), mac("mac-x86_64") };

/// Programs that crashed, the core files that Linux wrote, and gdb's answers about their
/// variables.
pub const Crash = struct { name: []const u8, file: []const u8, core: []const u8, variables: []const u8, places: []const u8 };

fn crash(comptime name: []const u8) Crash {
    return .{ .name = name, .file = @embedFile(name), .core = @embedFile(name ++ ".core.gz"), .variables = @embedFile(name ++ ".variables.txt"), .places = @embedFile(name ++ ".places.txt") };
}

pub const crashes = [_]Crash{ crash("x64-crash0"), crash("x64-crash2"), crash("arm-crash0"), crash("arm-crash2") };
