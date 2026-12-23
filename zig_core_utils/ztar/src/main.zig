//! ztar - keep many files in one archive, as GNU tar does.

const std = @import("std");
const core = @import("core");
const c = @import("common.zig");
const format = @import("format.zig");
const create = @import("create.zig");
const extract = @import("extract.zig");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: ztar OPERATION [OPTION]... [FILE]...
    \\Save many files in one archive and restore them from it.
    \\
    \\Examples:
    \\  ztar -cf archive.tar foo bar   create archive.tar from the files foo and bar
    \\  ztar -tvf archive.tar          list all files in archive.tar with details
    \\  ztar -xf archive.tar           extract all files from archive.tar
    \\
    \\Operations, of which one is needed:
    \\  -A, --catenate, --concatenate  append other archives (refused)
    \\  -c, --create                   create an archive
    \\  -d, --diff, --compare          compare an archive with the file system
    \\      --delete                   take members out (refused)
    \\  -r, --append                   append files (refused)
    \\  -t, --list                     list an archive
    \\  -u, --update                   append newer files (refused)
    \\  -x, --extract, --get           extract files from an archive
    \\-A, -r, -u and --delete change an archive in place, which can destroy it. They
    \\are refused until that is safe; make a new archive with -c.
    \\
    \\What to work on:
    \\  -f, --file=ARCHIVE             the archive; - for standard input or output
    \\  -C, --directory=DIR            change to DIR for the names that follow
    \\  -T, --files-from=FILE          take names from FILE, one on each line
    \\      --null, --no-null          names in FILE end with NUL
    \\      --verbatim-files-from      never take a line of FILE as an option
    \\      --exclude=PATTERN          leave out files that match a pattern
    \\  -X, --exclude-from=FILE        leave out files that match a pattern in FILE
    \\      --exclude-vcs              leave out what version control systems keep
    \\      --exclude-backups          leave out backup and lock files
    \\      --exclude-caches           leave out the contents of directories that have a
    \\                                   CACHEDIR.TAG, except that file (-under: that
    \\                                   too; -all: and the directory)
    \\      --exclude-tag=FILE         the same for directories that have FILE
    \\      --anchored, --no-anchored, --ignore-case, --no-ignore-case,
    \\      --wildcards, --no-wildcards, --wildcards-match-slash,
    \\      --no-wildcards-match-slash how patterns after the option match
    \\      --no-recursion, --recursion  whether directories include their contents
    \\      --one-file-system          stay on the file system of each operand
    \\  -N, --newer, --after-date=DATE only files changed since DATE, a date or a file
    \\      --newer-mtime=DATE         only files whose contents changed since DATE
    \\  -K, --starting-file=MEMBER     begin at MEMBER in the archive
    \\      --occurrence[=1]           only the first member with each name
    \\      --remove-files             remove files once they are safely in the archive;
    \\                                   those with attributes it cannot hold stay, but
    \\                                   macOS file flags and creation dates are lost
    \\      --ignore-failed-read       files that cannot be read are no error
    \\
    \\Compression, found out by itself when reading:
    \\  -a, --auto-compress            choose by the archive's suffix
    \\  -z, --gzip   -j, --bzip2   -J, --xz   --lzma   --zstd
    \\  -I, --use-compress-program=PROG  use PROG, which must accept -d
    \\                                 Creating anything but gzip, and reading bzip2,
    \\                                   needs the program of that name.
    \\
    \\What goes into an archive:
    \\  -H, --format=FORMAT            gnu (default), oldgnu, ustar, pax (posix) or v7
    \\  -h, --dereference              save the files that symbolic links point to
    \\      --hard-dereference         save a file with several names every time
    \\  -S, --sparse                   save files with holes without the holes
    \\      --sort=ORDER               none or name (inode counts as none)
    \\      --owner=NAME[:UID], --group=NAME[:GID], --mode=CHANGES, --mtime=DATE,
    \\      --clamp-mtime              attributes to give; clamp only makes older
    \\  -b, --blocking-factor=N        write N times 512 bytes at once (default 20)
    \\      --record-size=SIZE         the same in bytes
    \\
    \\Extracting:
    \\  -k, --keep-old-files           an existing file is an error
    \\      --skip-old-files           leave existing files alone
    \\      --keep-newer-files         leave files that are newer than their copy
    \\      --overwrite                write into existing files; if the archive is cut short,
    \\                                   the file then being written stays damaged
    \\  -U, --unlink-first             remove each file before extracting over it
    \\      --recursive-unlink         directories may be emptied to be replaced
    \\      --no-overwrite-dir         keep the attributes of existing directories
    \\      --keep-directory-symlink   keep links to directories that exist
    \\  -O, --to-stdout                write file contents to standard output
    \\  -p, --preserve-permissions, --same-permissions   ignore the umask
    \\      --no-same-permissions      the default for all but root
    \\      --same-owner, --no-same-owner   whether to restore owners (default for root)
    \\  -m, --touch                    do not restore modification times
    \\      --strip-components=N       drop N directories from the front of names
    \\  -i, --ignore-zeros             read on after the end mark
    \\
    \\Names and output:
    \\      --transform=EXPR, --xform  change names with a sed s command
    \\  -P, --absolute-names           keep leading slashes and "..", and extract links
    \\                                   that lead elsewhere at once
    \\      --numeric-owner            numbers in place of user and group names
    \\  -v, --verbose                  list the files; twice for details
    \\      --show-transformed-names   list names as --transform makes them
    \\      --full-time, --utc         how to show times
    \\  -R, --block-number             show where in the archive each member is
    \\      --totals                   print how much was read or written
    \\  -w, --interactive              ask about each file
    \\      --help, --version
    \\
    \\Exit status: 0 success, 1 files differ or changed while being read, 2 failure.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "ztar", help, run);
}

const O = enum {
    concatenate,
    create,
    compare,
    delete,
    append,
    list,
    update,
    extract,
    file,
    directory,
    files_from,
    null_names,
    no_null,
    verbatim,
    no_verbatim,
    exclude,
    exclude_from,
    exclude_vcs,
    exclude_backups,
    exclude_caches,
    exclude_caches_all,
    exclude_tag,
    exclude_tag_all,
    exclude_caches_under,
    exclude_tag_under,
    anchored,
    no_anchored,
    ignore_case,
    no_ignore_case,
    wildcards,
    no_wildcards,
    match_slash,
    no_match_slash,
    no_recursion,
    recursion,
    one_file_system,
    newer,
    newer_mtime,
    starting,
    occurrence,
    remove_files,
    ignore_failed,
    auto,
    gzip,
    bzip2,
    xz,
    lzma,
    zstd,
    program,
    no_auto,
    format,
    v7,
    posix,
    dereference,
    hard_dereference,
    sparse,
    sort,
    owner,
    group,
    mode,
    mtime,
    clamp,
    blocking,
    record,
    keep,
    skip,
    keep_newer,
    overwrite,
    unlink_first,
    recursive_unlink,
    no_overwrite_dir,
    keep_dir_links,
    to_stdout,
    preserve,
    no_same_permissions,
    same_owner,
    no_same_owner,
    touch,
    strip,
    ignore_zeros,
    transform,
    absolute,
    numeric,
    verbose,
    show_names,
    full_time,
    utc,
    block_number,
    totals,
    interactive,
    ignored,
    ignored_arg,
    help,
    version,
};
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .concatenate, .s = 'A', .l = "catenate" },
    .{ .id = .concatenate, .l = "concatenate" },
    .{ .id = .create, .s = 'c', .l = "create" },
    .{ .id = .compare, .s = 'd', .l = "diff" },
    .{ .id = .compare, .l = "compare" },
    .{ .id = .delete, .l = "delete" },
    .{ .id = .append, .s = 'r', .l = "append" },
    .{ .id = .list, .s = 't', .l = "list" },
    .{ .id = .update, .s = 'u', .l = "update" },
    .{ .id = .extract, .s = 'x', .l = "extract" },
    .{ .id = .extract, .l = "get" },
    .{ .id = .file, .s = 'f', .l = "file", .arg = .required },
    .{ .id = .directory, .s = 'C', .l = "directory", .arg = .required },
    .{ .id = .files_from, .s = 'T', .l = "files-from", .arg = .required },
    .{ .id = .null_names, .l = "null" },
    .{ .id = .no_null, .l = "no-null" },
    .{ .id = .verbatim, .l = "verbatim-files-from" },
    .{ .id = .no_verbatim, .l = "no-verbatim-files-from" },
    .{ .id = .exclude, .l = "exclude", .arg = .required },
    .{ .id = .exclude_from, .s = 'X', .l = "exclude-from", .arg = .required },
    .{ .id = .exclude_vcs, .l = "exclude-vcs" },
    .{ .id = .exclude_backups, .l = "exclude-backups" },
    .{ .id = .exclude_caches, .l = "exclude-caches" },
    .{ .id = .exclude_caches_all, .l = "exclude-caches-all" },
    .{ .id = .exclude_tag, .l = "exclude-tag", .arg = .required },
    .{ .id = .exclude_caches_under, .l = "exclude-caches-under" },
    .{ .id = .exclude_tag_under, .l = "exclude-tag-under", .arg = .required },
    .{ .id = .exclude_tag_all, .l = "exclude-tag-all", .arg = .required },
    .{ .id = .anchored, .l = "anchored" },
    .{ .id = .no_anchored, .l = "no-anchored" },
    .{ .id = .ignore_case, .l = "ignore-case" },
    .{ .id = .no_ignore_case, .l = "no-ignore-case" },
    .{ .id = .wildcards, .l = "wildcards" },
    .{ .id = .no_wildcards, .l = "no-wildcards" },
    .{ .id = .match_slash, .l = "wildcards-match-slash" },
    .{ .id = .no_match_slash, .l = "no-wildcards-match-slash" },
    .{ .id = .no_recursion, .l = "no-recursion" },
    .{ .id = .recursion, .l = "recursion" },
    .{ .id = .one_file_system, .l = "one-file-system" },
    .{ .id = .newer, .s = 'N', .l = "newer", .arg = .required },
    .{ .id = .newer, .l = "after-date", .arg = .required },
    .{ .id = .newer_mtime, .l = "newer-mtime", .arg = .required },
    .{ .id = .starting, .s = 'K', .l = "starting-file", .arg = .required },
    .{ .id = .occurrence, .l = "occurrence", .arg = .optional },
    .{ .id = .remove_files, .l = "remove-files" },
    .{ .id = .ignore_failed, .l = "ignore-failed-read" },
    .{ .id = .auto, .s = 'a', .l = "auto-compress" },
    .{ .id = .no_auto, .l = "no-auto-compress" },
    .{ .id = .gzip, .s = 'z', .l = "gzip" },
    .{ .id = .gzip, .l = "gunzip" },
    .{ .id = .gzip, .l = "ungzip" },
    .{ .id = .bzip2, .s = 'j', .l = "bzip2" },
    .{ .id = .xz, .s = 'J', .l = "xz" },
    .{ .id = .lzma, .l = "lzma" },
    .{ .id = .zstd, .l = "zstd" },
    .{ .id = .program, .s = 'I', .l = "use-compress-program", .arg = .required },
    .{ .id = .format, .s = 'H', .l = "format", .arg = .required },
    .{ .id = .v7, .l = "old-archive" },
    .{ .id = .v7, .l = "portability" },
    .{ .id = .posix, .l = "posix" },
    .{ .id = .dereference, .s = 'h', .l = "dereference" },
    .{ .id = .hard_dereference, .l = "hard-dereference" },
    .{ .id = .sparse, .s = 'S', .l = "sparse" },
    .{ .id = .sort, .l = "sort", .arg = .required },
    .{ .id = .owner, .l = "owner", .arg = .required },
    .{ .id = .group, .l = "group", .arg = .required },
    .{ .id = .mode, .l = "mode", .arg = .required },
    .{ .id = .mtime, .l = "mtime", .arg = .required },
    .{ .id = .clamp, .l = "clamp-mtime" },
    .{ .id = .blocking, .s = 'b', .l = "blocking-factor", .arg = .required },
    .{ .id = .record, .l = "record-size", .arg = .required },
    .{ .id = .keep, .s = 'k', .l = "keep-old-files" },
    .{ .id = .skip, .l = "skip-old-files" },
    .{ .id = .keep_newer, .l = "keep-newer-files" },
    .{ .id = .overwrite, .l = "overwrite" },
    .{ .id = .unlink_first, .s = 'U', .l = "unlink-first" },
    .{ .id = .recursive_unlink, .l = "recursive-unlink" },
    .{ .id = .no_overwrite_dir, .l = "no-overwrite-dir" },
    .{ .id = .keep_dir_links, .l = "keep-directory-symlink" },
    .{ .id = .to_stdout, .s = 'O', .l = "to-stdout" },
    .{ .id = .preserve, .s = 'p', .l = "preserve-permissions" },
    .{ .id = .preserve, .l = "same-permissions" },
    .{ .id = .no_same_permissions, .l = "no-same-permissions" },
    .{ .id = .same_owner, .l = "same-owner" },
    .{ .id = .no_same_owner, .l = "no-same-owner" },
    .{ .id = .no_same_owner, .s = 'o' },
    .{ .id = .touch, .s = 'm', .l = "touch" },
    .{ .id = .strip, .l = "strip-components", .arg = .required },
    .{ .id = .ignore_zeros, .s = 'i', .l = "ignore-zeros" },
    .{ .id = .transform, .l = "transform", .arg = .required },
    .{ .id = .transform, .l = "xform", .arg = .required },
    .{ .id = .absolute, .s = 'P', .l = "absolute-names" },
    .{ .id = .numeric, .l = "numeric-owner" },
    .{ .id = .verbose, .s = 'v', .l = "verbose" },
    .{ .id = .show_names, .l = "show-transformed-names" },
    .{ .id = .show_names, .l = "show-stored-names" },
    .{ .id = .full_time, .l = "full-time" },
    .{ .id = .utc, .l = "utc" },
    .{ .id = .block_number, .s = 'R', .l = "block-number" },
    .{ .id = .totals, .l = "totals", .arg = .optional },
    .{ .id = .interactive, .s = 'w', .l = "interactive" },
    .{ .id = .interactive, .l = "confirmation" },
    // Accepted because scripts give them; they ask for what happens anyway, or for
    // attributes that are neither saved nor restored here.
    .{ .id = .ignored, .s = 'B', .l = "read-full-records" },
    .{ .id = .ignored, .s = 's', .l = "preserve-order" },
    .{ .id = .ignored, .l = "same-order" },
    .{ .id = .ignored, .l = "force-local" },
    .{ .id = .ignored, .s = 'n', .l = "seek" },
    .{ .id = .ignored, .l = "no-seek" },
    .{ .id = .ignored, .l = "delay-directory-restore" },
    .{ .id = .ignored, .l = "no-delay-directory-restore" },
    .{ .id = .ignored, .l = "no-ignore-command-error" },
    .{ .id = .ignored, .l = "no-acls" },
    .{ .id = .ignored, .l = "no-selinux" },
    .{ .id = .ignored, .l = "no-xattrs" },
    .{ .id = .ignored_arg, .l = "warning", .arg = .required },
    .{ .id = .ignored_arg, .l = "checkpoint", .arg = .optional },
    .{ .id = .ignored_arg, .l = "quoting-style", .arg = .required },
    .{ .id = .help, .s = '?', .l = "help" },
    .{ .id = .version, .l = "version" },
};

/// The old form without a dash: letters first, then their arguments in order.
fn oldStyle(args: []const []const u8) []const []const u8 {
    if (args.len == 0 or args[0].len == 0 or args[0][0] == '-') return args;
    var r: std.ArrayListUnmanaged([]const u8) = .empty;
    var next: usize = 1;
    for (args[0]) |letter| {
        r.append(core.arena, core.dupe(&.{ '-', letter })) catch core.oom();
        const takes = for (options) |o| {
            if (o.s == letter) break o.arg == .required;
        } else false;
        if (!takes) continue;
        if (next >= args.len) core.usageErr(2, "Old option '{c}' requires an argument.", .{letter});
        r.append(core.arena, args[next]) catch core.oom();
        next += 1;
    }
    r.appendSlice(core.arena, args[next..]) catch core.oom();
    return r.items;
}

/// How patterns given from here on match.
var wild: ?bool = null;
var anchored: ?bool = null;
var slash: ?bool = null;
var fold = false;

var end_byte: u8 = '\n';
var verbatim = false;

fn run(raw: []const []const u8) u8 {
    core.write_error_status = 2;
    c.dirs.append(core.arena, ".") catch core.oom();
    var auto = false;
    var p: P = .init(oldStyle(raw), &options);
    p.usage_status = 64;
    // Operands belong to the directory of the last -C before them.
    var taken: usize = 0;
    while (true) {
        const item = p.next();
        while (taken < p.operands.items.len) : (taken += 1) addName(p.operands.items[taken]);
        const o = item orelse break;
        const v = o.value orelse "";
        switch (o.id) {
            .concatenate => operation(.concatenate),
            .create => operation(.create),
            .compare => operation(.compare),
            .delete => operation(.delete),
            .append => operation(.append),
            .list => operation(.list),
            .update => operation(.update),
            .extract => operation(.extract),
            .file => c.archive = v,
            .directory => c.dirs.append(core.arena, v) catch core.oom(),
            .files_from => namesFrom(v),
            .null_names => {
                end_byte = 0;
                verbatim = true;
            },
            .no_null => {
                end_byte = '\n';
                verbatim = false;
            },
            .verbatim => verbatim = true,
            .no_verbatim => verbatim = false,
            .exclude => exclude(v),
            .exclude_from => {
                const text = (if (std.mem.eql(u8, v, "-")) core.input.readAll(0) else core.input.readFile(v)) catch |e|
                    c.fatal("{f}: Cannot open: {s}", .{ c.sh(v), core.errno.message(e) });
                var it = std.mem.splitScalar(u8, text, '\n');
                while (it.next()) |l| if (l.len > 0) exclude(l);
            },
            .exclude_vcs => for ([_][]const u8{
                "CVS",      ".cvsignore", "RCS",       "SCCS",        ".git",         ".gitignore", ".gitattributes", ".gitmodules",
                ".svn",     ".arch-ids",  "{arch}",    "=RELEASE-ID", "=meta-update", "=update",    ".bzr",           ".bzrignore",
                ".bzrtags", ".hg",        ".hgignore", ".hgtags",     "_darcs",
            }) |x| c.excludes.append(core.arena, .{ .text = x, .wild = false, .anchored = false, .slash = true, .fold = false }) catch core.oom(),
            .exclude_backups => for ([_][]const u8{ ".#*", "*~", "#*#" }) |x|
                c.excludes.append(core.arena, .{ .text = x, .wild = true, .anchored = false, .slash = true, .fold = false }) catch core.oom(),
            .exclude_caches => c.exclude_caches = .contents,
            .exclude_caches_all => c.exclude_caches = .all,
            .exclude_caches_under => c.exclude_caches = .under,
            .exclude_tag_under => c.exclude_tags.append(core.arena, .{ .file = v, .how = .under }) catch core.oom(),
            .exclude_tag => c.exclude_tags.append(core.arena, .{ .file = v, .how = .contents }) catch core.oom(),
            .exclude_tag_all => c.exclude_tags.append(core.arena, .{ .file = v, .how = .all }) catch core.oom(),
            .anchored => anchored = true,
            .no_anchored => anchored = false,
            .ignore_case => fold = true,
            .no_ignore_case => fold = false,
            .wildcards => wild = true,
            .no_wildcards => wild = false,
            .match_slash => slash = true,
            .no_match_slash => slash = false,
            .no_recursion => c.recursion = false,
            .recursion => c.recursion = true,
            .one_file_system => c.one_file_system = true,
            .newer => c.newer = date(v, "newer"),
            .newer_mtime => c.newer_mtime = date(v, "newer-mtime"),
            .starting => c.starting = std.mem.trimEnd(u8, v, "/"),
            .occurrence => {
                c.occurrence = if (v.len == 0) 1 else count(v, "occurrence");
                if (c.occurrence != 1) core.usageErr(2, "only the first occurrence can be asked for", .{});
            },
            .remove_files => c.remove_files = true,
            .ignore_failed => c.ignore_failed_read = true,
            .auto => auto = true,
            .no_auto => auto = false,
            .gzip => compress(.gzip),
            .bzip2 => compress(.bzip2),
            .xz => compress(.xz),
            .lzma => compress(.lzma),
            .zstd => compress(.zstd),
            .program => {
                compress(.other);
                c.program = v;
                if (std.mem.trim(u8, v, " \t").len == 0) core.usageErr(2, "--use-compress-program needs a program", .{});
            },
            .format => c.kind = formatOf(v),
            .v7 => c.kind = .v7,
            .posix => c.kind = .pax,
            .dereference => c.dereference = true,
            .hard_dereference => c.hard_dereference = true,
            .sparse => c.sparse = true,
            .sort => c.by_name = core.opts.choice(bool, "--sort", v, &.{ .{ "none", false }, .{ "name", true }, .{ "inode", false } }, 2),
            .owner => {
                const x = nameAndId(v, true);
                c.owner = .{ .name = x[0], .id = x[1] };
            },
            .group => {
                const x = nameAndId(v, false);
                c.group = .{ .name = x[0], .id = x[1] };
            },
            .mode => c.mode = core.mode.Mode.parse(v) orelse core.usageErr(2, "Invalid mode given on option", .{}),
            .mtime => c.mtime = date(v, "mtime"),
            .clamp => c.clamp_mtime = true,
            .blocking => {
                c.blocking = std.math.cast(usize, std.fmt.parseInt(u32, v, 10) catch 0) orelse 0;
                if (c.blocking == 0 or c.blocking > 1 << 21) core.usageErr(2, "{f}: Invalid blocking factor", .{c.sh(v)});
            },
            .record => {
                const n = core.size.parse(v, &.{}) catch 0;
                if (n == 0 or n % format.block != 0 or n > 1 << 30) core.usageErr(2, "Record size must be a multiple of {d}.", .{format.block});
                c.blocking = @intCast(n / format.block);
            },
            .keep => c.old = .keep,
            .skip => c.old = .skip,
            .keep_newer => c.old = .newer,
            .overwrite => c.old = .overwrite,
            .unlink_first => c.old = .unlink_first,
            .recursive_unlink => c.recursive_unlink = true,
            .no_overwrite_dir => c.no_overwrite_dir = true,
            .keep_dir_links => c.keep_dir_links = true,
            .to_stdout => c.to_stdout = true,
            .preserve => c.same_permissions = true,
            .no_same_permissions => c.same_permissions = false,
            .same_owner => c.same_owner = true,
            .no_same_owner => c.same_owner = false,
            .touch => c.touch = true,
            .strip => c.strip = count(v, "strip-components"),
            .ignore_zeros => c.ignore_zeros = true,
            .transform => c.addRules(v),
            .absolute => c.absolute = true,
            .numeric => c.numeric = true,
            .verbose => c.verbose = @min(c.verbose + 1, 3),
            .show_names => c.show_transformed = true,
            .full_time => c.full_time = true,
            .utc => c.utc = true,
            .block_number => c.block_numbers = true,
            .totals => c.totals = true,
            .interactive => c.confirm = true,
            .ignored, .ignored_arg => {},
            .help => core.help(),
            .version => core.version(),
        }
    }
    const op = c.op orelse core.usageErr(2, "You must specify one of the '-Acdtrux', '--delete' or '--test-label' options", .{});
    // An archive changed in place can lose members, and nothing would say so.
    switch (op) {
        .append, .update, .concatenate, .delete => core.die(2, "-A, -r, -u and --delete are refused: changing an archive is not safe yet. Make a new one with -c", .{}),
        else => {},
    }
    if (c.archive == null) c.archive = core.getenv("TAPE") orelse "-";
    if (auto and op == .create and c.compression == .none) c.compression = bySuffix(c.archive.?);
    if (c.names.items.len == 0) switch (op) {
        .create => core.usageErr(2, "Cowardly refusing to create an empty archive", .{}),
        .append, .update, .concatenate, .delete => return 0,
        else => {},
    };
    // For archives, names are patterns only on request.
    if (op == .list or op == .extract or op == .compare or op == .delete) for (c.names.items) |*n| {
        n.pattern = wild orelse false;
    };
    switch (op) {
        .create => create.create(),
        .append, .update => create.append(),
        .concatenate => create.concatenate(),
        .delete => create.delete(),
        .list => extract.run(extract.list),
        .extract => extract.run(extract.extract),
        .compare => extract.run(extract.compare),
    }
    if (c.status == 2) core.warn("Exiting with failure status due to previous errors", .{});
    return c.status;
}

fn operation(op: c.Operation) void {
    if (c.op != null and c.op.? != op) core.usageErr(2, "You may not specify more than one '-Acdtrux', '--delete' or  '--test-label' option", .{});
    c.op = op;
}

fn compress(k: c.Compression) void {
    if (c.compression != .none and c.compression != k) core.usageErr(2, "Conflicting compression options", .{});
    c.compression = k;
}

fn formatOf(v: []const u8) format.Kind {
    const table = [_]struct { []const u8, format.Kind }{
        .{ "gnu", .gnu }, .{ "oldgnu", .gnu }, .{ "ustar", .ustar }, .{ "pax", .pax }, .{ "posix", .pax }, .{ "v7", .v7 },
    };
    for (table) |t| if (std.mem.eql(u8, t[0], v)) return t[1];
    core.usageErr(2, "{f}: Invalid archive format", .{c.sh(v)});
}

fn bySuffix(name: []const u8) c.Compression {
    const table = [_]struct { []const u8, c.Compression }{
        .{ ".gz", .gzip }, .{ ".tgz", .gzip }, .{ ".taz", .gzip },  .{ ".bz2", .bzip2 }, .{ ".tbz", .bzip2 }, .{ ".tbz2", .bzip2 }, .{ ".tz2", .bzip2 },
        .{ ".xz", .xz },   .{ ".txz", .xz },   .{ ".lzma", .lzma }, .{ ".tlz", .lzma },  .{ ".zst", .zstd },  .{ ".tzst", .zstd },
    };
    for (table) |t| if (std.mem.endsWith(u8, name, t[0])) return t[1];
    return .none;
}

fn count(v: []const u8, comptime option: []const u8) u64 {
    return std.fmt.parseInt(u32, v, 10) catch core.usageErr(2, "{f}: Invalid number of {s}", .{ c.sh(v), option });
}

/// "NAME:ID", a name, or a number, which then stands without a name if it has none.
fn nameAndId(v: []const u8, user: bool) struct { []const u8, u32 } {
    if (std.mem.lastIndexOfScalar(u8, v, ':')) |k| {
        const id = core.users.number(v[k + 1 ..]) orelse core.usageErr(2, "{f}: Invalid owner or group ID", .{c.sh(v)});
        return .{ v[0..k], id };
    }
    if (user) {
        if (core.users.byName(v)) |x| return .{ v, x.uid };
    } else if (core.users.groupByName(v)) |x| return .{ v, x.gid };
    const id = core.users.number(if (v.len > 0 and v[0] == '+') v[1..] else v) orelse core.usageErr(2, "{f}: Invalid {s}", .{ c.sh(v), if (user) "owner" else "group" });
    return .{ if (user) c.userName(id) else c.groupName(id), id };
}

/// A date, or the time of a file when it looks like a path.
fn date(v: []const u8, option: []const u8) sys.Time {
    if (v.len > 0 and (v[0] == '/' or v[0] == '.')) {
        const st = sys.stat(v) catch |e| c.fatal("{f}: Cannot stat: {s}", .{ c.sh(v), core.errno.message(e) });
        return st.mtime;
    }
    const zone = core.time.Zone.local();
    const t = core.date.parse(v, sys.now(.real), zone) orelse {
        // GNU treats what it cannot understand as the beginning of time, which with
        // -N would quietly take everything.
        core.usageErr(2, "Option --{s}: {f} is not a date", .{ option, core.q(v) });
    };
    return t;
}

fn addName(s: []const u8) void {
    if (s.len == 0) c.fatal("an empty string is not a file name", .{});
    c.names.append(core.arena, .{ .text = s, .dir = c.dirs.items.len - 1 }) catch core.oom();
}

fn exclude(v: []const u8) void {
    c.excludes.append(core.arena, .{
        .text = if (v.len > 1) std.mem.trimEnd(u8, v, "/") else v,
        .wild = wild orelse true,
        .anchored = anchored orelse false,
        .slash = slash orelse true,
        .fold = fold,
    }) catch core.oom();
}

/// Take names from a file; "-C DIR" and "--directory=DIR" in it change directory.
fn namesFrom(f: []const u8) void {
    const text = (if (std.mem.eql(u8, f, "-")) core.input.readAll(0) else core.input.readFile(f)) catch |e|
        c.fatal("{f}: Cannot open: {s}", .{ c.sh(f), core.errno.message(e) });
    var it = std.mem.splitScalar(u8, text, end_byte);
    var n: usize = 0;
    while (it.next()) |l| {
        n += 1;
        if (l.len == 0) continue;
        if (!verbatim and l[0] == '-') {
            const dir = if (std.mem.startsWith(u8, l, "--directory=")) l["--directory=".len..] else if (std.mem.startsWith(u8, l, "-C")) std.mem.trimStart(u8, l[2..], " \t") else "";
            if (dir.len > 0) c.dirs.append(core.arena, dir) catch core.oom() else core.usageErr(2, "{f}:{d}: unrecognized option", .{ c.sh(f), n });
            continue;
        }
        addName(l);
    }
}
