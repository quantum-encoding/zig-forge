//! zxz - expand .xz and .lzma files, as xz -d does. It does not compress.

const std = @import("std");
const core = @import("core");
const pack = core.digest.pack;

pub const std_options = core.std_options;

const help =
    \\Usage: zxz -d [OPTION]... [FILE]...
    \\Decompress FILEs in the .xz and .lzma format. Compressing is not supported.
    \\
    \\  -d, --decompress  decompress
    \\  -t, --test        test compressed file integrity
    \\  -c, --stdout      write to standard output and don't delete input files
    \\  -k, --keep        keep (don't delete) input files
    \\  -f, --force       force overwrite of output file and follow links
    \\  -q, --quiet       suppress warnings
    \\  -v, --verbose     be verbose
    \\  -h, --help        display this help and exit
    \\  -V, --version     output version information and exit
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\A file is removed only once its new version is complete, checked and safely on the
    \\disk, and has everything the file carried; otherwise it stays, with a message.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zxz", help, run);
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
    .format = .xz,
    .suffixes = &.{ .{ ".xz", "" }, .{ ".txz", ".tar" }, .{ ".lzma", "" }, .{ ".tlz", ".tar" } },
    .accepts = &.{ .xz, .lzma },
    .stdin = "(stdin)",
};

fn run(args: []const []const u8) u8 {
    var j: pack.Job = .{ .tool = &tool, .keep = false };
    if (std.mem.endsWith(u8, core.name, "unxz")) j.decompress = true;
    if (std.mem.endsWith(u8, core.name, "xzcat")) {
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
