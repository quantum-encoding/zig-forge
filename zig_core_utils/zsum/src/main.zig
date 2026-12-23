//! zsum - print a checksum and block count for each file, as GNU sum does.

const core = @import("core");
const sums = core.digest.sums;

pub const std_options = core.std_options;

const help =
    \\Usage: zsum [OPTION]... [FILE]...
    \\Print or check BSD (16-bit) checksums.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\  -r              use BSD sum algorithm (the default), use 1K blocks
    \\  -s, --sysv      use System V sum algorithm, use 512 bytes blocks
    \\      --help      display this help and exit
    \\      --version   output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zsum", help, run);
}

const O = enum { bsd, sysv, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .bsd, .s = 'r' },
    .{ .id = .sysv, .s = 's', .l = "sysv" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

fn run(args: []const []const u8) u8 {
    var alg: core.digest.hash.Alg = .bsd;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .bsd => alg = .bsd,
        .sysv => alg = .sysv,
        .help => core.help(),
        .version => core.version(),
    };
    return sums.print(&.{ .kind = .single, .alg = alg }, p.operands.items);
}
