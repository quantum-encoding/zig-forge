//! zgzip - compress or expand files in the gzip format, as GNU gzip does.
//! Run as gunzip it expands, as gzcat it expands to standard output.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const codec = core.digest.codec;
const pack = core.digest.pack;
const out = core.out;

pub const std_options = core.std_options;

const help =
    \\Usage: zgzip [OPTION]... [FILE]...
    \\Compress or uncompress FILEs (by default, compress FILES in-place).
    \\
    \\Mandatory arguments to long options are mandatory for short options too.
    \\
    \\  -c, --stdout      write on standard output, keep original files unchanged
    \\  -d, --decompress  decompress
    \\  -f, --force       force overwrite of output file and compress links
    \\  -h, --help        give this help
    \\  -k, --keep        keep (don't delete) input files
    \\  -l, --list        list compressed file contents
    \\  -n, --no-name     do not save or restore the original name and timestamp
    \\  -N, --name        save or restore the original name and timestamp
    \\  -q, --quiet       suppress all warnings
    \\  -r, --recursive   operate recursively on directories
    \\  -S, --suffix=SUF  use suffix SUF on compressed files
    \\  -t, --test        test compressed file integrity
    \\  -v, --verbose     verbose mode
    \\  -V, --version     display version number
    \\  -1, --fast        compress faster
    \\  -9, --best        compress better
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\WARNING: A file is removed once its new version is complete and checked, but before that is
    \\sure to be on the disk: a power cut soon after can lose both. On macOS
    \\resource forks, tags and other attributes are lost with it. Use -k for files that matter.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zgzip", help, run);
}

const O = enum { stdout, decompress, force, help, keep, list, no_name, name, quiet, recursive, suffix, @"test", verbose, version, level };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .stdout, .s = 'c', .l = "stdout" },
    .{ .id = .stdout, .l = "to-stdout" },
    .{ .id = .decompress, .s = 'd', .l = "decompress" },
    .{ .id = .decompress, .l = "uncompress" },
    .{ .id = .force, .s = 'f', .l = "force" },
    .{ .id = .help, .s = 'h', .l = "help" },
    .{ .id = .keep, .s = 'k', .l = "keep" },
    .{ .id = .list, .s = 'l', .l = "list" },
    .{ .id = .no_name, .s = 'n', .l = "no-name" },
    .{ .id = .name, .s = 'N', .l = "name" },
    .{ .id = .quiet, .s = 'q', .l = "quiet" },
    .{ .id = .quiet, .l = "silent" },
    .{ .id = .recursive, .s = 'r', .l = "recursive" },
    .{ .id = .suffix, .s = 'S', .l = "suffix", .arg = .required },
    .{ .id = .@"test", .s = 't', .l = "test" },
    .{ .id = .verbose, .s = 'v', .l = "verbose" },
    .{ .id = .version, .s = 'V', .l = "version" },
    .{ .id = .level, .s = '1', .l = "fast" },
    .{ .id = .level, .s = '2' },
    .{ .id = .level, .s = '3' },
    .{ .id = .level, .s = '4' },
    .{ .id = .level, .s = '5' },
    .{ .id = .level, .s = '6' },
    .{ .id = .level, .s = '7' },
    .{ .id = .level, .s = '8' },
    .{ .id = .level, .s = '9', .l = "best" },
};

const tool: pack.Tool = .{
    .format = .gzip,
    .suffixes = &.{
        .{ ".gz", "" }, .{ ".z", "" }, .{ ".tgz", ".tar" }, .{ ".taz", ".tar" },
        .{ "-gz", "" }, .{ "-z", "" }, .{ "_z", "" },
    },
    .accepts = &.{.gzip},
};

fn run(args: []const []const u8) u8 {
    var j: pack.Job = .{ .tool = &tool };
    var listing = false;
    if (std.mem.endsWith(u8, core.name, "gunzip")) j.decompress = true;
    if (std.mem.endsWith(u8, core.name, "gzcat")) {
        j.decompress = true;
        j.to_stdout = true;
    }
    var p: P = .init(args, &options);
    while (true) {
        // The parser knows options by what they mean; the level is in the letter.
        const before = p.cluster;
        const at = p.i;
        const o = p.next() orelse break;
        switch (o.id) {
            .stdout => j.to_stdout = true,
            .decompress => j.decompress = true,
            .force => j.force = true,
            .help => core.help(),
            .keep => j.keep = true,
            .list => listing = true,
            .no_name => j.names = false,
            .name => j.names = true,
            .quiet => {
                j.quiet = true;
                j.verbose = 0;
            },
            .recursive => j.recurse = true,
            .suffix => {
                j.suffix = o.value.?;
                if (o.value.?.len == 0 or std.mem.indexOfScalar(u8, o.value.?, '/') != null)
                    core.die(1, "invalid suffix {f}", .{core.q(o.value.?)});
            },
            .@"test" => {
                j.@"test" = true;
                j.decompress = true;
            },
            .verbose => {
                j.verbose +|= 1;
                j.quiet = false;
            },
            .version => core.version(),
            .level => j.level = levelOf(before, args, at, o.short),
        }
    }
    if (listing) return list(&j, p.operands.items);
    return pack.run(&j, p.operands.items);
}

fn levelOf(before: []const u8, args: []const []const u8, at: usize, is_short: bool) u4 {
    if (before.len > 0) return @intCast(before[0] - '0');
    var i = at;
    // Operands passed over on the way to this option are not options.
    while (args[i].len < 2 or args[i][0] != '-') i += 1;
    if (is_short) return @intCast(args[i][1] - '0');
    return if (args[i][2] == 'f') 1 else 9;
}

// ── --list ──────────────────────────────────────────────────────────────────

var in_buf: [128 * 1024]u8 = undefined;
var total_in: u64 = 0;
var total_out: u64 = 0;
var total_overhead: u64 = 0;

fn list(j: *pack.Job, files: []const []const u8) u8 {
    if (files.len == 0) one(j, 0, null);
    for (files) |given| {
        if (std.mem.eql(u8, given, "-")) {
            one(j, 0, null);
            continue;
        }
        var name = given;
        const fd = sys.open(name, .{ .nonblock = true }) catch |first| again: {
            if (first == error.ENOENT and !std.mem.endsWith(u8, name, ".gz")) {
                name = std.mem.concat(core.arena, u8, &.{ given, ".gz" }) catch core.oom();
                if (sys.open(name, .{ .nonblock = true })) |x| break :again x else |_| {}
            }
            core.fail(first, "{f}", .{core.qf(name)});
            j.status = 1;
            continue;
        };
        defer sys.close(fd);
        const st = sys.fstat(fd) catch null;
        if (st != null and st.?.isDir()) {
            if (!j.quiet) core.warn("{f} is a directory -- ignored", .{core.qf(name)});
            if (j.status == 0) j.status = 2;
            continue;
        }
        one(j, fd, name);
    }
    if (files.len > 1 and !j.quiet) line(total_in, total_out, total_overhead, "(totals)");
    return j.status;
}

/// Sizes come from decompressing the file: the length it stores is only the last
/// member's, and only its lower 32 bits.
var headed = false;

fn one(j: *pack.Job, fd: sys.fd_t, path: ?[]const u8) void {
    var src: codec.Source = .init(fd, &in_buf);
    var sink: codec.Sink = .{ .fd = null };
    const shown = path orelse "stdin";
    _ = decodeGzip(&src, &sink) catch |e| {
        const why = switch (e) {
            error.ReadFailed => core.errno.message(src.err orelse error.EIO),
            error.Truncated => "unexpected end of file",
            error.Unrecognized => "not in gzip format",
            else => "invalid compressed data",
        };
        out.flush();
        core.errOut().byte('\n');
        core.warn("{f}: {s}", .{ core.qf(shown), why });
        j.status = 1;
        return;
    };
    if (!headed and !j.quiet) out.write("         compressed        uncompressed  ratio uncompressed_name\n");
    headed = true;
    total_in += src.total;
    total_out += sink.total;
    total_overhead += sink.overhead;
    const name = if (path) |x| (if (x.len > 3 and std.mem.endsWith(u8, x, ".gz")) x[0 .. x.len - 3] else x) else "stdout";
    line(src.total, sink.total, sink.overhead, name);
}

fn decodeGzip(src: *codec.Source, sink: *codec.Sink) codec.Error!codec.Outcome {
    if (try codec.detect(src) != .gzip) return if (src.reader.bufferedLen() < 2) error.Truncated else error.Unrecognized;
    return codec.decode(.gzip, src, sink);
}

fn line(small: u64, plain: u64, overhead: u64, name: []const u8) void {
    out.print("{d: >19} {d: >19} {s} {s}\n", .{ small, plain, pack.ratio(plain, small -| overhead), name });
}
