//! zhashsum - print or check checksums, with the algorithm chosen by an option.
//! Output and checking are those of GNU sha256sum and its relatives.

const core = @import("core");
const sums = core.digest.sums;

pub const std_options = core.std_options;

const help =
    \\Usage: zhashsum [OPTION]... [FILE]...
    \\Print or check checksums using various hash algorithms.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\Algorithm options (default is SHA256):
    \\      --md5             use MD5
    \\      --sha1            use SHA-1
    \\      --sha224          use SHA-224
    \\      --sha256          use SHA-256 (default)
    \\      --sha384          use SHA-384
    \\      --sha512          use SHA-512
    \\      --blake2b         use BLAKE2b with 256 bits
    \\      --blake2s         use BLAKE2s with 256 bits
    \\      --blake3          use BLAKE3
    \\
    \\Other options:
    \\  -b, --binary          mark the lines as read in binary mode
    \\  -c, --check           read checksums from the FILEs and check them
    \\  -t, --text            mark the lines as read in text mode (default)
    \\  -z, --zero            end each output line with NUL, not newline,
    \\                          and disable file name escaping
    \\
    \\The following five options are useful only when verifying checksums:
    \\      --ignore-missing  don't fail or report status for missing files
    \\      --quiet           don't print OK for each successfully verified file
    \\      --status          don't output anything, status code shows success
    \\      --strict          exit non-zero for improperly formatted checksum lines
    \\  -w, --warn            warn about improperly formatted checksum lines
    \\
    \\  -h, --help            display this help and exit
    \\      --version         output version information and exit
    \\
    \\When checking, use the algorithm that the checksums were made with.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zhashsum", help, run);
}

const O = enum { md5, sha1, sha224, sha256, sha384, sha512, blake2b, blake2s, blake3, binary, check, ignore_missing, quiet, status, strict, text, warn, zero, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .md5, .l = "md5" },
    .{ .id = .sha1, .l = "sha1" },
    .{ .id = .sha224, .l = "sha224" },
    .{ .id = .sha256, .l = "sha256" },
    .{ .id = .sha384, .l = "sha384" },
    .{ .id = .sha512, .l = "sha512" },
    .{ .id = .blake2b, .l = "blake2b" },
    .{ .id = .blake2s, .l = "blake2s" },
    .{ .id = .blake3, .l = "blake3" },
    .{ .id = .binary, .s = 'b', .l = "binary" },
    .{ .id = .check, .s = 'c', .l = "check" },
    .{ .id = .ignore_missing, .l = "ignore-missing" },
    .{ .id = .quiet, .l = "quiet" },
    .{ .id = .status, .l = "status" },
    .{ .id = .strict, .l = "strict" },
    .{ .id = .text, .s = 't', .l = "text" },
    .{ .id = .warn, .s = 'w', .l = "warn" },
    .{ .id = .zero, .s = 'z', .l = "zero" },
    .{ .id = .help, .s = 'h', .l = "help" },
    .{ .id = .version, .l = "version" },
};

fn run(args: []const []const u8) u8 {
    var c: sums.Config = .{ .kind = .single, .alg = .sha256 };
    var checking = false;
    var binary: ?bool = null;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        inline .md5, .sha1, .sha224, .sha256, .sha384, .sha512, .blake2b, .blake2s, .blake3 => |t| {
            c.alg = @field(core.digest.hash.Alg, @tagName(t));
            c.size = if (t == .blake2b) 32 else 0;
        },
        .binary => binary = true,
        .text => binary = false,
        .check => checking = true,
        .ignore_missing => c.ignore_missing = true,
        .strict => c.strict = true,
        .quiet, .status, .warn => {
            c.quiet = o.id == .quiet;
            c.status = o.id == .status;
            c.warn = o.id == .warn;
        },
        .zero => c.delim = 0,
        .help => core.help(),
        .version => core.version(),
    };
    c.binary = binary orelse false;
    return sums.finish(&c, p.operands.items, checking, false, binary != null);
}
