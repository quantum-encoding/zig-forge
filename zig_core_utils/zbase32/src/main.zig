//! zbase32 - encode or decode data as printable text, as GNU base32 does.

const core = @import("core");

pub const std_options = core.std_options;

const help =
    \\Usage: zbase32 [OPTION]... [FILE]
    \\Base32 encode or decode FILE, or standard input, to standard output.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\  -d, --decode          decode data
    \\  -i, --ignore-garbage  when decoding, ignore non-alphabet characters
    \\  -w, --wrap=COLS       wrap encoded lines after COLS character (default 76).
    \\                          Use 0 to disable line wrapping
    \\      --help            display this help and exit
    \\      --version         output version information and exit
    \\
    \\When decoding, the input may contain newlines in addition to the bytes of
    \\the formal alphabet. Use --ignore-garbage to attempt to recover from any
    \\other non-alphabet bytes in the encoded stream.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zbase32", help, run);
}

fn run(args: []const []const u8) u8 {
    return core.digest.encode.main(.base32, args);
}
