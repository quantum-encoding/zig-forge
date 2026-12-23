//! zsha256sum - print or check SHA256 checksums, as GNU sha256sum does.

const core = @import("core");
const sums = core.digest.sums;

pub const std_options = core.std_options;

const help =
    \\Usage: zsha256sum [OPTION]... [FILE]...
    \\Print or check SHA256 (256-bit) checksums.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\  -b, --binary          mark the lines as read in binary mode
    \\  -c, --check           read checksums from the FILEs and check them
    \\      --tag             create a BSD-style checksum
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
    \\      --help            display this help and exit
    \\      --version         output version information and exit
    \\
    \\The sums are computed as described in FIPS-180-2. Binary and text mode differ
    \\only in the character before the name.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zsha256sum", help, run);
}

fn run(args: []const []const u8) u8 {
    return sums.main(.single, .sha256, args);
}
