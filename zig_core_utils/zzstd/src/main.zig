//! zzstd - expand .zst files, as zstd -d does. It does not compress.

const std = @import("std");
const core = @import("core");
const pack = core.digest.pack;

pub const std_options = core.std_options;

const help =
    \\Usage: zzstd -d [OPTION]... [FILE]...
    \\Decompress FILEs in the .zst format. Compressing is not supported.
    \\
    \\  -d, --decompress  decompress
    \\  -t, --test        test compressed file integrity
    \\  -c, --stdout      write to standard output and don't delete input files
    \\  -k, --keep        keep (don't delete) input files (the default)
    \\      --rm          delete input files after successful decompression
    \\  -f, --force       force overwrite of output file and follow links
    \\  -q, --quiet       suppress warnings
    \\  -v, --verbose     be verbose
    \\  -h, --help        display this help and exit
    \\  -V, --version     output version information and exit
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\WARNING: With --rm a file is removed once its new version is complete and checked, but before
    \\that is sure to be on the disk: a power cut soon after can lose both. On macOS
    \\resource forks, tags and other attributes are lost with it. Do without --rm for files that matter.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zzstd", help, run);
}

const O = enum { stdout, decompress, force, keep, remove, quiet, @"test", verbose, level, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .stdout, .s = 'c', .l = "stdout" },
    .{ .id = .stdout, .l = "to-stdout" },
    .{ .id = .decompress, .s = 'd', .l = "decompress" },
    .{ .id = .decompress, .l = "uncompress" },
    .{ .id = .force, .s = 'f', .l = "force" },
    .{ .id = .keep, .s = 'k', .l = "keep" },
    .{ .id = .remove, .l = "rm" },
    .{ .id = .quiet, .s = 'q', .l = "quiet" },
    .{ .id = .@"test", .s = 't', .l = "test" },
    .{ .id = .verbose, .s = 'v', .l = "verbose" },
    .{ .id = .level, .s = '0' },
    .{ .id = .level, .s = '1' },
    .{ .id = .level, .s = '2' },
    .{ .id = .level, .s = '3' },
    .{ .id = .level, .s = '4' },
    .{ .id = .level, .s = '5' },
    .{ .id = .level, .s = '6' },
    .{ .id = .level, .s = '7' },
    .{ .id = .level, .s = '8' },
    .{ .id = .level, .s = '9' },
    .{ .id = .help, .s = 'h', .l = "help" },
    .{ .id = .version, .s = 'V', .l = "version" },
};

const tool: pack.Tool = .{
    .format = .zstd,
    .suffixes = &.{ .{ ".zst", "" }, .{ ".tzst", ".tar" } },
    .accepts = &.{.zstd},
    .warning = 1,
    .stdin = "/*stdin*\\",
};

fn run(args: []const []const u8) u8 {
    var j: pack.Job = .{ .tool = &tool, .keep = true };
    if (std.mem.endsWith(u8, core.name, "unzstd")) j.decompress = true;
    if (std.mem.endsWith(u8, core.name, "zstdcat")) {
        j.decompress = true;
        j.to_stdout = true;
    }
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .stdout => j.to_stdout = true,
        .decompress => j.decompress = true,
        .force => j.force = true,
        .keep => j.keep = true,
        .remove => j.keep = false,
        .quiet => j.quiet = true,
        .@"test" => {
            j.@"test" = true;
            j.decompress = true;
        },
        .verbose => j.verbose +|= 1,
        .level => {},
        .help => core.help(),
        .version => core.version(),
    };
    if (!j.decompress) core.die(1, "compressing is not supported; use -d to decompress", .{});
    return pack.run(&j, p.operands.items);
}
