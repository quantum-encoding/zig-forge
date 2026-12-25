//! The command line, read as zstd 1.5.7 reads it.

const std = @import("std");
const console = @import("console.zig");
const say = console.say;

const Options = @This();

pub const Operation = enum { compress, decompress, check, list };

operation: Operation = .compress,
level: i32 = 3,
ultra: bool = false,
long: bool = false,
window_log: ?u32 = null,
checksum: bool = true,
content_size: bool = true,
dictionary_id: bool = true,
/// Of what comes from the standard input.
stream_size: ?u64 = null,
dictionary: ?[]const u8 = null,
patch_from: ?[]const u8 = null,
memory: u64 = 0,
sparse: ?bool = null,
pass_through: ?bool = null,
exclude_compressed: bool = false,
/// "-" is the standard output.
output: ?[]const u8 = null,
directory: ?[]const u8 = null,
mirror: ?[]const u8 = null,
remove: bool = false,
force: bool = false,
force_stdout: bool = false,
follow_links: bool = false,
recursive: bool = false,
progress: ?bool = null,
files: std.ArrayList([]const u8) = .empty,
lists: std.ArrayList([]const u8) = .empty,
/// The letter that is no option.
bad: ?[2]u8 = null,

/// The program ends with this status and without doing anything.
pub const Ending = union(enum) { go_on, exit: u8 };

pub const version = "0.1.0";
pub const welcome = "*** Zstandard CLI (zzstd) v" ++ version ++ ", of zig-forge ***\n";

pub fn parse(o: *Options, arena: std.mem.Allocator, args: []const []const u8, level_variable: ?[]const u8) !Ending {
    const program = std.fs.path.basename(if (args.len > 0) args[0] else "zzstd");
    if (std.mem.eql(u8, program, "zunzstd") or std.mem.eql(u8, program, "unzstd")) o.operation = .decompress;
    if (std.mem.eql(u8, program, "zzstdcat") or std.mem.eql(u8, program, "zstdcat")) {
        o.operation = .decompress;
        o.force = true;
        o.force_stdout = true;
        o.follow_links = true;
        o.pass_through = true;
        o.output = "-";
        console.level = 1;
    }
    if (level_variable) |v| if (v.len > 0) {
        if (std.fmt.parseInt(i32, v, 10)) |n| o.level = n else |_| {
            say(2, "Ignore environment variable setting ZSTD_CLEVEL={f}: not a valid integer value \n", .{console.name(v)});
        }
    };

    var a: Args = .{ .all = args };
    var only_files = false;
    while (a.next()) |arg| {
        if (only_files or arg.len == 0 or arg[0] != '-' or arg.len == 1) {
            if (arg.len > 0) try o.files.append(arena, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            only_files = true;
            continue;
        }
        const end = (if (arg[1] == '-') o.word(arena, arg, &a) else o.letters(arg[1..], &a)) catch |e| switch (e) {
            error.Usage => {
                say(1, "Incorrect parameter: {f} \n", .{console.name(if (o.bad) |*c| c else arg)});
                if (console.level >= 2) std.debug.print("{s}", .{usage});
                return .{ .exit = 1 };
            },
            error.NoField => {
                say(1, "error: missing command argument \n", .{});
                return .{ .exit = 1 };
            },
            error.OptionAsField => {
                say(1, "error: command cannot be separated from its argument by another command \n", .{});
                return .{ .exit = 1 };
            },
            error.NumberTooLarge => {
                say(1, "error: numeric value overflows 32-bit unsigned int \n", .{});
                return .{ .exit = 1 };
            },
            error.Unsupported => {
                say(1, "zstd: {f} is not supported \n", .{console.name(arg)});
                return .{ .exit = 1 };
            },
            else => return e,
        };
        if (end != .go_on) return end;
    }
    return .go_on;
}

const Args = struct {
    all: []const []const u8,
    at: usize = 0,

    fn next(a: *Args) ?[]const u8 {
        if (a.at + 1 >= a.all.len) return null;
        a.at += 1;
        return a.all[a.at];
    }

    /// What follows an option: after "=", or the next argument.
    fn field(a: *Args, rest: []const u8) ![]const u8 {
        if (rest.len > 0) {
            if (rest[0] != '=') return error.Usage;
            return if (rest.len == 1) error.NoField else rest[1..];
        }
        const v = a.next() orelse return error.NoField;
        if (v.len == 0) return error.NoField;
        return if (v[0] == '-') error.OptionAsField else v;
    }

    fn number(a: *Args, rest: []const u8) !u64 {
        var v = try a.field(rest);
        const n = try take(&v);
        return if (v.len > 0) error.Usage else n;
    }
};

/// A number, which K or M may follow, from the start of `s`.
fn take(s: *[]const u8) !u64 {
    var n: u64 = 0;
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s.*[i])) : (i += 1) {
        n = n * 10 + (s.*[i] - '0');
        if (n > std.math.maxInt(u32)) return error.NumberTooLarge;
    }
    if (i < s.len) {
        const shift: u6 = switch (s.*[i]) {
            'K' => 10,
            'M' => 20,
            else => 0,
        };
        if (shift > 0) {
            n <<= shift;
            i += 1;
            if (i < s.len and s.*[i] == 'i') i += 1;
            if (i < s.len and s.*[i] == 'B') i += 1;
        }
    }
    s.* = s.*[i..];
    return n;
}

fn letters(o: *Options, all: []const u8, a: *Args) !Ending {
    var s = all;
    while (s.len > 0) {
        if (std.ascii.isDigit(s[0])) {
            o.level = @intCast(@min(try take(&s), 1 << 20));
            continue;
        }
        const c = s[0];
        s = s[1..];
        switch (c) {
            'V' => return print(if (console.level < 2) version ++ "\n" else welcome),
            'H' => return print(usage ++ more_usage),
            'h' => return print(usage),
            'z' => o.operation = .compress,
            'd' => o.operation = .decompress,
            't' => o.operation = .check,
            'l' => o.operation = .list,
            'c' => {
                o.force_stdout = true;
                o.output = "-";
            },
            'o', 'D' => {
                const has = s.len > 0 and s[0] == '=';
                const v = try a.field(if (has) s else "");
                if (c == 'o') o.output = v else o.dictionary = v;
                if (has) s = "";
            },
            'n' => {},
            'f' => o.forced(),
            'v' => console.level += 1,
            'q' => console.level -= 1,
            'k' => o.remove = false,
            'C' => o.checksum = true,
            'M' => o.memory = try take(&s),
            'r' => o.recursive = true,
            // Threads and the size of their jobs change nothing here.
            'T', 'B' => _ = try take(&s),
            'b', 'e', 'i', 'S', 's', 'p', 'P' => return error.Unsupported,
            else => {
                o.bad = .{ '-', c };
                return error.Usage;
            },
        }
    }
    return .go_on;
}

fn forced(o: *Options) void {
    o.force = true;
    o.force_stdout = true;
    o.follow_links = true;
}

const Word = enum {
    @"--list",
    @"--compress",
    @"--decompress",
    @"--uncompress",
    @"--force",
    @"--version",
    @"--help",
    @"--verbose",
    @"--quiet",
    @"--stdout",
    @"--ultra",
    @"--check",
    @"--no-check",
    @"--sparse",
    @"--no-sparse",
    @"--pass-through",
    @"--no-pass-through",
    @"--test",
    @"--no-dictID",
    @"--keep",
    @"--rm",
    @"--content-size",
    @"--no-content-size",
    @"--no-progress",
    @"--progress",
    @"--exclude-compressed",
    @"--max",
    // These say how zstd is to go about its work, and change nothing here.
    @"--asyncio",
    @"--no-asyncio",
    @"--single-thread",
    @"--format=zstd",
    @"--mmap-dict",
    @"--no-mmap-dict",
    @"--row-match-finder",
    @"--no-row-match-finder",
    @"--auto-threads=physical",
    @"--auto-threads=logical",
    // And these cannot be had.
    @"--train",
    @"--train-cover",
    @"--train-fastcover",
    @"--train-legacy",
    @"--adapt",
    @"--rsyncable",
    @"--format=gzip",
    @"--format=xz",
    @"--format=lzma",
    @"--format=lz4",
    @"--compress-literals",
    @"--no-compress-literals",
    @"--show-default-cparams",
    @"--priority=rt",
};

fn word(o: *Options, arena: std.mem.Allocator, arg: []const u8, a: *Args) !Ending {
    if (std.meta.stringToEnum(Word, arg)) |w| switch (w) {
        .@"--list" => o.operation = .list,
        .@"--compress" => o.operation = .compress,
        .@"--decompress", .@"--uncompress" => o.operation = .decompress,
        .@"--test" => o.operation = .check,
        .@"--force" => o.forced(),
        .@"--version" => return o.letters("V", a),
        .@"--help" => return o.letters("H", a),
        .@"--verbose" => console.level += 1,
        .@"--quiet" => console.level -= 1,
        .@"--stdout" => return o.letters("c", a),
        .@"--ultra" => o.ultra = true,
        .@"--max" => {
            o.ultra = true;
            o.level = 22;
        },
        .@"--check" => o.checksum = true,
        .@"--no-check" => o.checksum = false,
        .@"--sparse" => o.sparse = true,
        .@"--no-sparse" => o.sparse = false,
        .@"--pass-through" => o.pass_through = true,
        .@"--no-pass-through" => o.pass_through = false,
        .@"--no-dictID" => o.dictionary_id = false,
        .@"--keep" => o.remove = false,
        .@"--rm" => o.remove = true,
        .@"--content-size" => o.content_size = true,
        .@"--no-content-size" => o.content_size = false,
        .@"--progress" => o.progress = true,
        .@"--no-progress" => o.progress = false,
        .@"--exclude-compressed" => o.exclude_compressed = true,
        .@"--asyncio",
        .@"--no-asyncio",
        .@"--single-thread",
        .@"--format=zstd",
        .@"--mmap-dict",
        .@"--no-mmap-dict",
        .@"--row-match-finder",
        .@"--no-row-match-finder",
        .@"--auto-threads=physical",
        .@"--auto-threads=logical",
        => {},
        else => return error.Unsupported,
    } else if (after(arg, "--long")) |rest| {
        // Never less than what was asked for before.
        o.long = true;
        o.ultra = true;
        var log: u32 = 27;
        if (rest.len > 0) {
            if (rest[0] != '=') return error.Usage;
            log = try digits(rest[1..]);
        }
        if (o.window_log == null) o.window_log = log;
    } else if (after(arg, "--fast")) |rest| {
        o.level = -1;
        if (rest.len > 0) {
            if (rest[0] != '=') return error.Usage;
            const n = try digits(rest[1..]);
            if (n == 0) return error.Usage;
            o.level = -@as(i32, @intCast(@min(n, 1 << 17)));
        }
    } else if (after(arg, "--zstd=")) |rest| {
        var each = std.mem.splitScalar(u8, rest, ',');
        while (each.next()) |p| {
            const v = after(p, "windowLog=") orelse after(p, "wlog=") orelse return error.Unsupported;
            o.window_log = try digits(v);
        }
    } else if (after(arg, "--memory") orelse after(arg, "--memlimit-decompress") orelse after(arg, "--memlimit")) |rest| {
        o.memory = try a.number(rest);
    } else if (after(arg, "--threads") orelse after(arg, "--block-size") orelse after(arg, "--size-hint")) |rest| {
        _ = try a.number(rest);
    } else if (after(arg, "--stream-size")) |rest| {
        o.stream_size = try a.number(rest);
    } else if (after(arg, "--output-dir-flat")) |rest| {
        o.directory = try a.field(rest);
    } else if (after(arg, "--output-dir-mirror")) |rest| {
        o.mirror = try a.field(rest);
    } else if (after(arg, "--patch-from")) |rest| {
        o.patch_from = try a.field(rest);
        o.ultra = true;
    } else if (after(arg, "--filelist")) |rest| {
        try o.lists.append(arena, try a.field(rest));
    } else {
        for ([_][]const u8{ "--train", "--adapt=", "--trace", "--target-compressed-block-size", "--maxdict", "--dictID" }) |p| {
            if (after(arg, p) != null) return error.Unsupported;
        }
        return error.Usage;
    }
    return .go_on;
}

fn digits(s: []const u8) !u32 {
    var v = s;
    const n = try take(&v);
    if (s.len == 0 or v.len > 0) return error.Usage;
    return std.math.cast(u32, n) orelse error.NumberTooLarge;
}

fn after(s: []const u8, start: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, s, start)) s[start.len..] else null;
}

fn print(text: []const u8) Ending {
    std.Io.File.stdout().writeStreamingAll(console.io, text) catch return .{ .exit = 1 };
    return .{ .exit = 0 };
}

const usage =
    \\Compress or decompress the INPUT file(s); reads from STDIN if INPUT is `-` or not provided.
    \\
    \\Usage: zzstd [OPTIONS...] [INPUT... | -] [-o OUTPUT]
    \\
    \\Options:
    \\  -o OUTPUT                     Write output to a single file, OUTPUT.
    \\  -k, --keep                    Preserve INPUT file(s). [Default]
    \\  --rm                          Remove INPUT file(s) after success.
    \\
    \\  -#                            Compression level, 1 to 19. [Default: 3]
    \\
    \\  -d, --decompress              Decompress .zst and .xz files.
    \\  -D DICT                       Use DICT as the dictionary.
    \\
    \\  -f, --force                   Overwrite files, follow links, use the terminal.
    \\
    \\  -h                            Display short usage and exit.
    \\  -H, --help                    Display full help and exit.
    \\  -V, --version                 Display the program version and exit.
    \\
;

const more_usage =
    \\
    \\Advanced options:
    \\  -c, --stdout                  Write to STDOUT and keep the INPUT file(s).
    \\  -v, --verbose                 Enable verbose output; repeat for more.
    \\  -q, --quiet                   Suppress warnings; pass twice to suppress errors.
    \\  --[no-]progress               Show or hide the progress counter.
    \\  -r                            Operate recursively on directories.
    \\  --filelist LIST               Read a list of files to operate on from LIST.
    \\  --output-dir-flat DIR         Store processed files in DIR.
    \\  --output-dir-mirror DIR       Store processed files in DIR, with their directories.
    \\  --[no-]check                  Write or verify XXH64 checksums. [Default: Yes]
    \\  --                            Treat remaining arguments as files.
    \\
    \\Advanced compression options:
    \\  --ultra                       Enable levels beyond 19, up to 22.
    \\  --max                         As --ultra -22.
    \\  --fast[=#]                    Very fast compression levels. [Default: 1]
    \\  --long[=#]                    Long distance matching with window log #. [Default: 27]
    \\  --zstd=wlog=#                 Set the window log.
    \\  --patch-from=REF              Use REF as the reference point.
    \\  --exclude-compressed          Only compress files that are not already compressed.
    \\  --stream-size=#               Specify size of streaming input from STDIN.
    \\  --no-dictID                   Don't write the dictionary's ID.
    \\  --[no-]content-size           Write the content's size. [Default: Yes]
    \\  -T#, -B#                      Accepted; one thread is used.
    \\
    \\Advanced decompression options:
    \\  -l                            Print information about .zst files.
    \\  -t, --test                    Test compressed file integrity.
    \\  -M#, --memory=#               Set the memory usage limit. [Default: 128 MiB]
    \\  --[no-]sparse                 Write sparse files. [Default: Yes, for files]
    \\  --[no-]pass-through           Pass through uncompressed files as-is.
    \\
;
