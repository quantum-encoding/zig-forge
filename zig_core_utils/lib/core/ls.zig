//! Directory listing for ls, dir and vdir, which differ only in their defaults.

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");
const quote = @import("quote.zig");
const Stat = sys.Stat;
const S = sys.S;
const out = core.out;

pub const Program = enum { ls, dir, vdir };

pub const help =
    \\Usage: zls [OPTION]... [FILE]...
    \\List information about the FILEs (the current directory by default).
    \\Sort entries alphabetically if none of -cftuvSUX nor --sort is specified.
    \\
    \\  -a, --all                  do not ignore entries starting with .
    \\  -A, --almost-all           do not list implied . and ..
    \\      --author               with -l, print the author of each file
    \\  -b, --escape               print C-style escapes for nongraphic characters
    \\      --block-size=SIZE      with -l, scale sizes by SIZE when printing them
    \\  -B, --ignore-backups       do not list implied entries ending with ~
    \\  -c                         with -lt: sort by, and show, ctime;
    \\                             with -l: show ctime and sort by name;
    \\                             otherwise: sort by ctime, newest first
    \\  -C                         list entries by columns
    \\      --color[=WHEN]         color the output WHEN: always, auto, never
    \\  -d, --directory            list directories themselves, not their contents
    \\  -f                         same as -a -U
    \\  -F, --classify[=WHEN]      append indicator (one of */=>@|) to entries
    \\      --file-type            likewise, except do not append '*'
    \\      --format=WORD          across, horizontal (-x), commas (-m), long (-l),
    \\                             single-column (-1), verbose (-l), vertical (-C)
    \\      --full-time            like -l --time-style=full-iso
    \\  -g                         like -l, but do not list owner
    \\      --group-directories-first  group directories before files
    \\  -G, --no-group             in a long listing, don't print group names
    \\  -h, --human-readable       with -l and -s, print sizes like 1K 234M 2G etc.
    \\      --si                   likewise, but use powers of 1000 not 1024
    \\  -H, --dereference-command-line  follow symbolic links on the command line
    \\      --dereference-command-line-symlink-to-dir
    \\                             follow each such link that points to a directory
    \\      --hide=PATTERN         do not list implied entries matching PATTERN
    \\      --hyperlink[=WHEN]     hyperlink file names WHEN: always, auto, never
    \\      --indicator-style=WORD  append indicator: none, slash (-p),
    \\                             file-type (--file-type), classify (-F)
    \\  -i, --inode                print the index number of each file
    \\  -I, --ignore=PATTERN       do not list implied entries matching PATTERN
    \\  -k, --kibibytes            default to 1024-byte blocks
    \\  -l                         use a long listing format
    \\  -L, --dereference          show information for what a link references
    \\  -m                         fill width with a comma separated list of entries
    \\  -n, --numeric-uid-gid      like -l, but list numeric user and group IDs
    \\  -N, --literal              print entry names without quoting
    \\  -o                         like -l, but do not list group information
    \\  -p, --indicator-style=slash  append / indicator to directories
    \\  -q, --hide-control-chars   print ? instead of nongraphic characters
    \\      --show-control-chars   show nongraphic characters as-is
    \\  -Q, --quote-name           enclose entry names in double quotes
    \\      --quoting-style=WORD   literal, locale, shell, shell-always,
    \\                             shell-escape, shell-escape-always, c, escape
    \\  -r, --reverse              reverse order while sorting
    \\  -R, --recursive            list subdirectories recursively
    \\  -s, --size                 print the allocated size of each file, in blocks
    \\  -S                         sort by file size, largest first
    \\      --sort=WORD            none (-U), size (-S), time (-t), version (-v),
    \\                             extension (-X), name, width
    \\      --time=WORD            atime (-u), ctime (-c), birth, mtime
    \\      --time-style=STYLE     full-iso, long-iso, iso, locale, or +FORMAT
    \\  -t                         sort by time, newest first
    \\  -T, --tabsize=COLS         assume tab stops at each COLS instead of 8
    \\  -u                         like -c with atime
    \\  -U                         do not sort; list entries in directory order
    \\  -v                         natural sort of (version) numbers within text
    \\  -w, --width=COLS           set output width to COLS.  0 means no limit
    \\  -x                         list entries by lines instead of by columns
    \\  -X                         sort alphabetically by entry extension
    \\  -Z, --context              accepted and ignored
    \\      --zero                 end each output line with NUL, not newline
    \\  -1                         list one file per line
    \\      --help                 display this help and exit
    \\      --version              output version information and exit
    \\
    \\Exit status: 0 if OK, 1 if minor problems (e.g., cannot access
    \\subdirectory), 2 if serious trouble (e.g., cannot access command-line
    \\argument).
    \\
;

const O = enum {
    all, almost_all, author, escape, block_size, backups, ctime, columns, color, directory, dired, f, classify, file_type,
    format, full_time, g, dirs_first, no_group, human, si, deref_args, deref_args_dir, hide, hyperlink, indicator, inode,
    ignore, kibi, long, deref, commas, numeric, literal, o, slash, hide_control, show_control, quote_name, quoting,
    reverse, recursive, size, by_size, sort, time, time_style, by_time, tabsize, atime, unsorted, by_version, width,
    across, by_ext, context, zero, one, help, version,
};
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .all, .s = 'a', .l = "all" },
    .{ .id = .almost_all, .s = 'A', .l = "almost-all" },
    .{ .id = .author, .l = "author" },
    .{ .id = .escape, .s = 'b', .l = "escape" },
    .{ .id = .block_size, .l = "block-size", .arg = .required },
    .{ .id = .backups, .s = 'B', .l = "ignore-backups" },
    .{ .id = .ctime, .s = 'c' },
    .{ .id = .columns, .s = 'C' },
    .{ .id = .color, .l = "color", .arg = .optional },
    .{ .id = .directory, .s = 'd', .l = "directory" },
    .{ .id = .dired, .s = 'D', .l = "dired" },
    .{ .id = .f, .s = 'f' },
    .{ .id = .classify, .s = 'F' },
    .{ .id = .classify, .l = "classify", .arg = .optional },
    .{ .id = .file_type, .l = "file-type" },
    .{ .id = .format, .l = "format", .arg = .required },
    .{ .id = .full_time, .l = "full-time" },
    .{ .id = .g, .s = 'g' },
    .{ .id = .dirs_first, .l = "group-directories-first" },
    .{ .id = .no_group, .s = 'G', .l = "no-group" },
    .{ .id = .human, .s = 'h', .l = "human-readable" },
    .{ .id = .si, .l = "si" },
    .{ .id = .deref_args, .s = 'H', .l = "dereference-command-line" },
    .{ .id = .deref_args_dir, .l = "dereference-command-line-symlink-to-dir" },
    .{ .id = .hide, .l = "hide", .arg = .required },
    .{ .id = .hyperlink, .l = "hyperlink", .arg = .optional },
    .{ .id = .indicator, .l = "indicator-style", .arg = .required },
    .{ .id = .inode, .s = 'i', .l = "inode" },
    .{ .id = .ignore, .s = 'I', .l = "ignore", .arg = .required },
    .{ .id = .kibi, .s = 'k', .l = "kibibytes" },
    .{ .id = .long, .s = 'l' },
    .{ .id = .deref, .s = 'L', .l = "dereference" },
    .{ .id = .commas, .s = 'm' },
    .{ .id = .numeric, .s = 'n', .l = "numeric-uid-gid" },
    .{ .id = .literal, .s = 'N', .l = "literal" },
    .{ .id = .o, .s = 'o' },
    .{ .id = .slash, .s = 'p' },
    .{ .id = .hide_control, .s = 'q', .l = "hide-control-chars" },
    .{ .id = .show_control, .l = "show-control-chars" },
    .{ .id = .quote_name, .s = 'Q', .l = "quote-name" },
    .{ .id = .quoting, .l = "quoting-style", .arg = .required },
    .{ .id = .reverse, .s = 'r', .l = "reverse" },
    .{ .id = .recursive, .s = 'R', .l = "recursive" },
    .{ .id = .size, .s = 's', .l = "size" },
    .{ .id = .by_size, .s = 'S' },
    .{ .id = .sort, .l = "sort", .arg = .required },
    .{ .id = .time, .l = "time", .arg = .required },
    .{ .id = .time_style, .l = "time-style", .arg = .required },
    .{ .id = .by_time, .s = 't' },
    .{ .id = .tabsize, .s = 'T', .l = "tabsize", .arg = .required },
    .{ .id = .atime, .s = 'u' },
    .{ .id = .unsorted, .s = 'U' },
    .{ .id = .by_version, .s = 'v' },
    .{ .id = .width, .s = 'w', .l = "width", .arg = .required },
    .{ .id = .across, .s = 'x' },
    .{ .id = .by_ext, .s = 'X' },
    .{ .id = .context, .s = 'Z', .l = "context" },
    .{ .id = .zero, .l = "zero" },
    .{ .id = .one, .s = '1' },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const Format = enum { long, one, columns, across, commas };
const Sort = enum { name, none, time, size, ext, version, width };
const Which = enum { mtime, ctime, atime, btime };
const Indicator = enum { none, slash, file_type, classify };
const When = enum { always, auto, never };

/// How sizes are scaled: by a fixed unit with an optional suffix, or human.
const Unit = struct {
    human: bool = false,
    si: bool = false,
    size: u64 = 1024,
    suffix: []const u8 = "",
};

var format: Format = undefined;
var sort: Sort = undefined;
var which: Which = .mtime;
var indicator: Indicator = .none;
var style: quote.Style = undefined;
var qopt: quote.Opt = .{};
var show_all: enum { no, almost, all } = .no;
var skip_backups = false;
var hide: std.ArrayListUnmanaged([]const u8) = .empty;
var ignore: std.ArrayListUnmanaged([]const u8) = .empty;
var show_inode = false;
var show_blocks = false;
var show_owner = true;
var show_group = true;
var show_author = false;
var numeric = false;
var recursive = false;
var reverse = false;
var dirs_first = false;
var as_file = false;
var deref: enum { never, args_dir, args, always } = .never;
var width: usize = 80;
var tabsize: usize = 8;
var eol: u8 = '\n';
var block_unit: Unit = .{};
var size_unit: Unit = .{ .size = 1 };
var time_old: []const u8 = "%b %e  %Y";
var time_new: []const u8 = "%b %e %H:%M";
var zone: core.time.Zone = undefined;
var now: sys.Time = undefined;
var names: core.users.Names = .{};
var status: u8 = 0;
var hyperlink = false;
var context = false;
var dired = false;
/// Byte offsets of names and of directory headings, for --dired.
var name_at: std.ArrayListUnmanaged(u64) = .empty;
var head_at: std.ArrayListUnmanaged(u64) = .empty;
var host: []const u8 = "";

const File = struct {
    name: []const u8,
    /// Path used to look the file up.
    path: []const u8,
    kind: sys.Kind,
    ino: u64 = 0,
    st: ?Stat = null,
    link: ?[]const u8 = null,
    /// What a symbolic link leads to; null when it leads nowhere.
    link_st: ?Stat = null,
    from_args: bool = false,
    quoted: bool = false,
    /// Display columns of the name with its quotes.
    cols: usize = 0,

    fn isDir(f: *const File) bool {
        return f.kind == .dir;
    }
};

/// Files are added to this memory and dropped together after each directory.
var mem: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

fn trouble(serious: bool) void {
    if (serious) status = 2 else if (status == 0) status = 1;
}

pub fn run(program: Program, args: []const []const u8) u8 {
    core.write_error_status = 2;
    const tty = sys.isatty(1);
    var fmt: ?Format = null;
    var sort_opt: ?Sort = null;
    var style_opt: ?quote.Style = null;
    var hide_control: ?bool = null;
    var width_opt: ?usize = null;
    var tab_opt: ?usize = null;
    var color: When = .never;
    var time_given = false;
    var time_style: ?[]const u8 = null;
    var deref_opt: ?@TypeOf(deref) = null;
    var kibi = false;
    var unit_given = false;
    zone = .local();
    now = sys.now(.real);

    if (core.getenv("LS_BLOCK_SIZE") orelse core.getenv("BLOCK_SIZE")) |v| if (parseUnit(v)) |x| {
        block_unit = x;
        size_unit = x;
        unit_given = true;
    };
    if (!unit_given and core.getenv("POSIXLY_CORRECT") != null) block_unit.size = 512;

    var p: P = .init(args, &options);
    p.usage_status = 2;
    while (p.next()) |x| switch (x.id) {
        .all => show_all = .all,
        .almost_all => show_all = .almost,
        .author => show_author = true,
        .escape => style_opt = .escape,
        .block_size => {
            block_unit = parseUnit(x.value.?) orelse core.die(2, "invalid --block-size argument {f}", .{core.q(x.value.?)});
            size_unit = block_unit;
            unit_given = true;
        },
        .backups => skip_backups = true,
        .ctime => {
            which = .ctime;
            time_given = true;
        },
        .columns => fmt = .columns,
        .color => color = whenArg("--color", x.value),
        .directory => as_file = true,
        .dired => dired = true,
        .f => {
            show_all = .all;
            sort_opt = .none;
        },
        .classify => {
            const w = whenArg("--classify", x.value);
            if (w == .always or (w == .auto and tty)) indicator = .classify;
        },
        .file_type => indicator = .file_type,
        .format => fmt = core.opts.choice(Format, "--format", x.value.?, &.{
            .{ "verbose", .long },   .{ "long", .long },         .{ "commas", .commas },
            .{ "horizontal", .across }, .{ "across", .across },  .{ "vertical", .columns },
            .{ "single-column", .one },
        }, 1),
        .full_time => {
            fmt = .long;
            time_style = "full-iso";
        },
        .g => {
            fmt = .long;
            show_owner = false;
        },
        .dirs_first => dirs_first = true,
        .no_group => show_group = false,
        .human => {
            block_unit = .{ .human = true };
            size_unit = block_unit;
            unit_given = true;
        },
        .si => {
            block_unit = .{ .human = true, .si = true };
            size_unit = block_unit;
            unit_given = true;
        },
        .deref_args => deref_opt = .args,
        .deref_args_dir => deref_opt = .args_dir,
        .hide => hide.append(core.arena, x.value.?) catch core.oom(),
        .hyperlink => {
            const w = whenArg("--hyperlink", x.value);
            hyperlink = w == .always or (w == .auto and tty);
        },
        .indicator => indicator = core.opts.choice(Indicator, "--indicator-style", x.value.?, &.{
            .{ "none", .none }, .{ "slash", .slash }, .{ "file-type", .file_type }, .{ "classify", .classify },
        }, 1),
        .inode => show_inode = true,
        .ignore => ignore.append(core.arena, x.value.?) catch core.oom(),
        .kibi => kibi = true,
        .long => fmt = .long,
        .deref => deref_opt = .always,
        .commas => fmt = .commas,
        .numeric => {
            fmt = .long;
            numeric = true;
        },
        .literal => style_opt = .literal,
        .o => {
            fmt = .long;
            show_group = false;
        },
        .slash => indicator = .slash,
        .hide_control => hide_control = true,
        .show_control => hide_control = false,
        .quote_name => style_opt = .c,
        .quoting => style_opt = core.opts.choice(quote.Style, "--quoting-style", x.value.?, &quoting_words, 1),
        .reverse => reverse = true,
        .recursive => recursive = true,
        .size => show_blocks = true,
        .by_size => sort_opt = .size,
        .sort => sort_opt = core.opts.choice(Sort, "--sort", x.value.?, &.{
            .{ "none", .none }, .{ "size", .size },       .{ "time", .time },   .{ "version", .version },
            .{ "extension", .ext }, .{ "name", .name }, .{ "width", .width },
        }, 1),
        .time => {
            time_given = true;
            which = core.opts.choice(Which, "--time", x.value.?, &.{
                .{ "atime", .atime }, .{ "access", .atime }, .{ "use", .atime }, .{ "ctime", .ctime },
                .{ "status", .ctime }, .{ "mtime", .mtime }, .{ "modification", .mtime },
                .{ "birth", .btime }, .{ "creation", .btime },
            }, 1);
        },
        .time_style => time_style = x.value,
        .by_time => sort_opt = .time,
        .tabsize => tab_opt = number(x.value.?) orelse core.die(2, "invalid tab size: {f}", .{core.q(x.value.?)}),
        .atime => {
            which = .atime;
            time_given = true;
        },
        .unsorted => sort_opt = .none,
        .by_version => sort_opt = .version,
        .width => width_opt = number(x.value.?) orelse core.die(2, "invalid line width: {f}", .{core.q(x.value.?)}),
        .across => fmt = .across,
        .by_ext => sort_opt = .ext,
        .context => context = true,
        .zero => {
            eol = 0;
            if (fmt == null or fmt.? != .long) fmt = .one;
            style_opt = .literal;
            hide_control = false;
            color = .never;
        },
        .one => if (fmt == null or fmt.? != .long) {
            fmt = .one;
        },
        .help => core.help(),
        .version => core.version(),
    };
    if (!unit_given) {
        // Without a unit, sizes are in bytes while allocations are in blocks.
        size_unit = .{ .size = 1 };
        if (kibi) block_unit = .{};
    }
    format = fmt orelse switch (program) {
        .ls => if (tty) .columns else .one,
        .dir => .columns,
        .vdir => .long,
    };
    sort = sort_opt orelse if (time_given and format != .long) .time else .name;
    style = style_opt orelse envStyle() orelse if (program != .ls) .escape else if (tty) .shell_escape else .literal;
    qopt = .{ .utf8 = core.utf8, .hide = hide_control orelse (program == .ls and tty) };
    if (format == .columns or format == .across or format == .commas) {
        width = width_opt orelse envNumber("COLUMNS") orelse if (sys.winsize(1)) |w| (if (w.cols > 0) w.cols else 80) else 80;
        tabsize = tab_opt orelse envNumber("TABSIZE") orelse 8;
    }
    if (dired) format = .long;
    if (hyperlink) host = (sys.uname() catch sys.Uname{}).nodename();
    if (format == .long) setTimeStyle(time_style orelse core.getenv("TIME_STYLE") orelse "locale");
    if (color == .always or (color == .auto and tty)) colors.start();
    if (colors.on) tabsize = 0;
    deref = deref_opt orelse if (as_file or indicator == .classify or format == .long) .never else .args_dir;

    listAll(p.operands.items);
    if (colors.used and !colors.standard()) colors.reset();
    if (dired) {
        offsets("//DIRED//", name_at.items);
        offsets("//SUBDIRED//", head_at.items);
        for (quoting_words) |x| if (x[1] == style) {
            out.print("//DIRED-OPTIONS// --quoting-style={s}\n", .{x[0]});
            break;
        };
    }
    return status;
}

fn offsets(label: []const u8, at: []const u64) void {
    if (at.len == 0) return;
    out.write(label);
    for (at) |n| out.print(" {d}", .{n});
    out.byte('\n');
}

const quoting_words = [_]struct { []const u8, quote.Style }{
    .{ "literal", .literal },           .{ "shell", .shell },
    .{ "shell-always", .shell_always }, .{ "shell-escape", .shell_escape },
    .{ "shell-escape-always", .shell_escape_always }, .{ "c", .c },
    .{ "c-maybe", .c },                 .{ "escape", .escape },
    .{ "locale", .locale },             .{ "clocale", .c },
};

fn envStyle() ?quote.Style {
    const v = core.getenv("QUOTING_STYLE") orelse return null;
    for (quoting_words) |w| if (std.mem.eql(u8, w[0], v)) return w[1];
    core.warn("ignoring invalid value of environment variable QUOTING_STYLE: {f}", .{core.q(v)});
    return null;
}

fn number(s: []const u8) ?usize {
    return std.fmt.parseInt(usize, s, 10) catch null;
}

fn envNumber(name: []const u8) ?usize {
    const v = core.getenv(name) orelse return null;
    if (v.len == 0) return null;
    return number(v);
}

fn whenArg(opt: []const u8, v: ?[]const u8) When {
    return core.opts.choice(When, opt, v orelse return .always, &.{
        .{ "always", .always }, .{ "yes", .always }, .{ "force", .always },
        .{ "never", .never },   .{ "no", .never },   .{ "none", .never },
        .{ "auto", .auto },     .{ "tty", .auto },   .{ "if-tty", .auto },
    }, 1);
}

fn parseUnit(v0: []const u8) ?Unit {
    var v = v0;
    if (v.len > 0 and v[0] == '\'') v = v[1..];
    if (std.mem.eql(u8, v, "human-readable")) return .{ .human = true };
    if (std.mem.eql(u8, v, "si")) return .{ .human = true, .si = true };
    const n = core.size.parse(v, &.{}) catch return null;
    if (n == 0) return null;
    // "K" alone prints the unit after each number; "1K" does not.
    return .{ .size = n, .suffix = if (std.ascii.isDigit(v[0])) "" else v };
}

fn scale(b: []u8, bytes: u64, u: Unit) []const u8 {
    if (u.human) return core.size.human(b, bytes, u.si);
    return std.fmt.bufPrint(b, "{d}{s}", .{ std.math.divCeil(u64, bytes, u.size) catch unreachable, u.suffix }) catch unreachable;
}

fn posixLocale() bool {
    for ([_][]const u8{ "LC_ALL", "LC_TIME", "LANG" }) |k| {
        const v = core.getenv(k) orelse continue;
        if (v.len > 0) return std.mem.eql(u8, v, "C") or std.mem.eql(u8, v, "POSIX");
    }
    return true;
}

fn setTimeStyle(s0: []const u8) void {
    var s = s0;
    if (std.mem.startsWith(u8, s, "posix-")) {
        // These styles apply only outside the POSIX locale.
        if (posixLocale()) return;
        s = s[6..];
    }
    if (s.len > 0 and s[0] == '+') {
        var it = std.mem.splitScalar(u8, s[1..], '\n');
        time_old = it.next().?;
        time_new = it.next() orelse time_old;
        return;
    }
    const T = enum { full, long, iso, locale };
    const words = [_]struct { []const u8, T }{
        .{ "full-iso", .full }, .{ "long-iso", .long }, .{ "iso", .iso }, .{ "locale", .locale },
    };
    var hit: ?T = null;
    for (words) |x| if (s.len > 0 and std.mem.startsWith(u8, x[0], s) and hit == null) {
        hit = x[1];
    };
    switch (hit orelse {
        core.warn("invalid argument {f} for 'time style'", .{core.q(s0)});
        core.errOut().write("Valid arguments are:\n  - [posix-]full-iso\n  - [posix-]long-iso\n  - [posix-]iso\n" ++
            "  - [posix-]locale\n  - +FORMAT (e.g., +%H:%M) for a 'date'-style format\n");
        core.usage(2);
    }) {
        .full => {
            time_old = "%Y-%m-%d %H:%M:%S.%N %z";
            time_new = time_old;
        },
        .long => {
            time_old = "%Y-%m-%d %H:%M";
            time_new = time_old;
        },
        .iso => {
            time_old = "%Y-%m-%d ";
            time_new = "%m-%d %H:%M";
        },
        .locale => {},
    }
}

// ── Collecting ──────────────────────────────────────────────────────────────

const Seen = struct { dev: u64, ino: u64 };

const Pending = struct { path: []const u8, from_args: bool, depth: usize };

/// Whether every file needs its metadata rather than only its name and type.
fn needsStat() bool {
    return format == .long or show_blocks or sort == .time or sort == .size or
        colors.needsStat();
}

fn listAll(args: []const []const u8) void {
    var files: std.ArrayListUnmanaged(File) = .empty;
    var dirs: std.ArrayListUnmanaged(Pending) = .empty;
    const none = args.len == 0;
    if (none) {
        if (as_file) add(&files, core.arena, sys.cwd, ".", ".", .dir, 0, true) else dirs.append(core.arena, .{ .path = ".", .from_args = true, .depth = 0 }) catch core.oom();
    }
    for (args) |a| add(&files, core.arena, sys.cwd, a, a, .unknown, 0, true);
    order(files.items);
    // Directories named beside files still count for the widths of columns.
    measure(files.items);
    if (!as_file) {
        var rest: std.ArrayListUnmanaged(File) = .empty;
        for (files.items) |f| {
            if (f.isDir()) {
                dirs.append(core.arena, .{ .path = f.name, .from_args = true, .depth = 0 }) catch core.oom();
            } else rest.append(core.arena, f) catch core.oom();
        }
        files = rest;
    }
    const some = files.items.len > 0;
    if (some) {
        show(files.items);
        if (dirs.items.len > 0) out.byte('\n');
    }
    const header = recursive or some or args.len > 1;
    var first = true;
    // Directories still to list, the next one last.
    std.mem.reverse(Pending, dirs.items);
    var trail: std.ArrayListUnmanaged(Seen) = .empty;
    while (dirs.pop()) |d| {
        trail.items.len = @min(trail.items.len, d.depth);
        if (!directory(d, header, &first, &dirs, &trail)) continue;
    }
}

fn directory(d: Pending, header: bool, first: *bool, dirs: *std.ArrayListUnmanaged(Pending), trail: *std.ArrayListUnmanaged(Seen)) bool {
    var it = sys.Dir.open(sys.cwd, d.path, .follow) catch |e| {
        core.fail(e, "cannot open directory {f}", .{core.qa(d.path)});
        trouble(d.from_args);
        return false;
    };
    defer it.deinit();
    if (recursive) {
        const st = sys.fstat(it.fd) catch |e| {
            core.fail(e, "cannot determine device and inode of {f}", .{core.qa(d.path)});
            trouble(d.from_args);
            return false;
        };
        const id: Seen = .{ .dev = st.dev(), .ino = st.ino };
        for (trail.items) |t| if (std.meta.eql(t, id)) {
            core.warn("{f}: not listing already-listed directory", .{core.qf(d.path)});
            trouble(true);
            return false;
        };
        trail.append(core.arena, id) catch core.oom();
    }
    if (header) {
        if (!first.*) out.byte('\n');
        if (hyperlink) linkStart(d.path);
        if (dired) out.write("  ");
        if (dired) head_at.append(core.arena, out.position()) catch core.oom();
        var o = qopt;
        o.colon = true;
        quote.put(out, d.path, style, o);
        if (dired) head_at.append(core.arena, out.position()) catch core.oom();
        if (hyperlink) out.write("\x1b]8;;\x07");
        out.write(":\n");
    }
    first.* = false;
    dir_path = d.path;
    _ = mem.reset(.retain_capacity);
    const a = mem.allocator();
    var files: std.ArrayListUnmanaged(File) = .empty;
    while (it.next() catch |e| blk: {
        core.fail(e, "reading directory {f}", .{core.qa(d.path)});
        trouble(d.from_args);
        break :blk null;
    }) |e| {
        if (skipped(e.name)) continue;
        const n = a.dupe(u8, e.name) catch core.oom();
        add(&files, a, it.fd, n, n, e.kind, e.ino, false);
    }
    order(files.items);
    if (format == .long or show_blocks) {
        var blocks: u64 = 0;
        for (files.items) |f| blocks += if (f.st) |s| s.blocks else 0;
        var b: [64]u8 = undefined;
        if (dired) out.write("  ");
        out.print("total {s}", .{scale(&b, blocks * 512, block_unit)});
        out.byte(eol);
    }
    measure(files.items);
    show(files.items);
    if (recursive) {
        var i = files.items.len;
        while (i > 0) {
            i -= 1;
            const f = files.items[i];
            if (!f.isDir() or std.mem.eql(u8, f.name, ".") or std.mem.eql(u8, f.name, "..")) continue;
            dirs.append(core.arena, .{ .path = core.join(d.path, f.name), .from_args = false, .depth = d.depth + 1 }) catch core.oom();
        }
    }
    return true;
}

/// Directory being listed, for messages and hyperlinks.
var dir_path: []const u8 = "";

fn skipped(n: []const u8) bool {
    if (n[0] == '.') {
        if (show_all == .no) return true;
        if (show_all == .almost and (n.len == 1 or std.mem.eql(u8, n, ".."))) return true;
    }
    if (skip_backups and n[n.len - 1] == '~') return true;
    const o: core.glob.Options = .{ .period = true, .utf8 = core.utf8 };
    if (show_all == .no) for (hide.items) |h| if (core.glob.match(h, n, o)) return true;
    for (ignore.items) |h| if (core.glob.match(h, n, o)) return true;
    return false;
}

fn kindOf(st: Stat) sys.Kind {
    return switch (st.kind()) {
        S.IFREG => .file,
        S.IFDIR => .dir,
        S.IFLNK => .link,
        S.IFCHR => .char,
        S.IFBLK => .block,
        S.IFIFO => .fifo,
        S.IFSOCK => .socket,
        else => .unknown,
    };
}

fn add(files: *std.ArrayListUnmanaged(File), a: std.mem.Allocator, dir: sys.fd_t, name: []const u8, path: []const u8, kind: sys.Kind, ino: u64, from_args: bool) void {
    var f: File = .{ .name = name, .path = path, .kind = kind, .ino = ino, .from_args = from_args };
    const follow = deref == .always or (from_args and deref == .args);
    const want = needsStat() or from_args or kind == .unknown or
        (deref == .always and kind == .link and (recursive or indicator != .none or dirs_first)) or (show_inode and (deref == .always or kind == .dir)) or
        (indicator == .classify and kind == .file);
    if (want) {
        var r: sys.Error!Stat = undefined;
        if (follow) {
            r = sys.statAt(dir, path, .follow);
        } else if (from_args and deref == .args_dir) {
            // Follow only a link that leads to a directory.
            r = sys.statAt(dir, path, .follow);
            if (r) |s| {
                if (!s.isDir()) r = sys.statAt(dir, path, .nofollow);
            } else |e| if (e == error.ENOENT or e == error.ELOOP) {
                r = sys.statAt(dir, path, .nofollow);
            }
        } else r = sys.statAt(dir, path, .nofollow);
        if (r) |s| {
            f.st = s;
            f.kind = kindOf(s);
            f.ino = s.ino;
        } else |e| {
            const full = if (from_args or std.mem.eql(u8, dir_path, ".")) name else core.join(dir_path, name);
            core.fail(e, "cannot access {f}", .{core.qa(full)});
            trouble(from_args);
            if (from_args) return;
        }
    }
    if (f.kind == .link and (format == .long or colors.on or dirs_first)) {
        var b: [4096]u8 = undefined;
        if (format == .long and f.st != null) if (sys.readlinkAt(dir, path, &b)) |t| {
            f.link = a.dupe(u8, t) catch core.oom();
        } else |e| {
            core.fail(e, "cannot read symbolic link {f}", .{core.qa(name)});
            trouble(from_args);
        };
        if (colors.on or dirs_first or indicator != .none) f.link_st = sys.statAt(dir, path, .follow) catch null;
    }
    if (style == .shell or style == .shell_escape) f.quoted = quote.needsQuotes(name, style == .shell_escape, qopt);
    files.append(a, f) catch core.oom();
}

// ── Sorting ─────────────────────────────────────────────────────────────────

fn order(files: []File) void {
    if (sort == .none or files.len < 2) return;
    // Records are large, so sort references and then move each record once.
    const a = mem.allocator();
    const refs = a.alloc(*const File, files.len) catch core.oom();
    const copy = a.dupe(File, files) catch core.oom();
    for (copy, refs) |*f, *x| x.* = f;
    std.sort.pdq(*const File, refs, {}, less);
    for (refs, files) |x, *f| f.* = x.*;
}

fn timeOf(s: Stat) sys.Time {
    return switch (which) {
        .mtime => s.mtime,
        .ctime => s.ctime,
        .atime => s.atime,
        .btime => s.btime orelse .{ .sec = -1, .nsec = 0 },
    };
}

fn ext(n: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, n, '.')) |i| n[i..] else "";
}

fn linksToDir(f: *const File) bool {
    return f.isDir() or (f.link_st != null and f.link_st.?.isDir());
}

fn less(_: void, a: *const File, b: *const File) bool {
    if (dirs_first) {
        const x = linksToDir(a);
        const y = linksToDir(b);
        if (x != y) return x;
    }
    var o: std.math.Order = .eq;
    switch (sort) {
        .time => o = timeOf(b.st orelse return b.st != null).order(timeOf(a.st orelse return false)),
        .size => o = std.math.order(if (b.st) |s| s.size else 0, if (a.st) |s| s.size else 0),
        .ext => o = std.mem.order(u8, ext(a.name), ext(b.name)),
        .version => o = core.vercmp.order(a.name, b.name),
        .width => o = std.math.order(displayWidth(a.*), displayWidth(b.*)),
        .name, .none => {},
    }
    if (o == .eq) o = sys.collate(a.name, b.name);
    return if (reverse) o == .gt else o == .lt;
}

// ── Showing ─────────────────────────────────────────────────────────────────

/// Counts display columns of what quoting produces.
const Measure = struct {
    n: usize = 0,

    pub fn byte(m: *Measure, _: u8) void {
        m.n += 1;
    }
    pub fn write(m: *Measure, s: []const u8) void {
        m.n += columnsOf(s);
    }
};

/// Terminal columns of a string: wide East Asian characters and emoji take two,
/// combining marks none.
pub fn columnsOf(s: []const u8) usize {
    if (!core.utf8) return s.len;
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const cp: u21 = if (len > 1 and i + len <= s.len) std.unicode.utf8Decode(s[i..][0..len]) catch 0xfffd else s[i];
        i += @min(len, s.len - i);
        n += switch (cp) {
            0x300...0x36f, 0x200b...0x200f, 0x20d0...0x20f0, 0xfe00...0xfe0f => 0,
            0x1100...0x115f, 0x2e80...0x303e, 0x3041...0xa4cf, 0xac00...0xd7a3, 0xf900...0xfaff, 0xfe30...0xfe6f, 0xff00...0xff60, 0xffe0...0xffe6, 0x1f300...0x1f64f, 0x1f900...0x1f9ff, 0x20000...0x3fffd => 2,
            else => 1,
        };
    }
    return n;
}

fn displayWidth(f: File) usize {
    var m: Measure = .{};
    quote.put(&m, f.name, style, qopt);
    return m.n;
}

fn suffixOf(kind: sys.Kind, st: ?Stat) u8 {
    if (indicator == .none) return 0;
    if (kind == .dir) return '/';
    if (indicator == .slash) return 0;
    return switch (kind) {
        .link => '@',
        .fifo => '|',
        .socket => '=',
        .file => if (indicator == .classify and st != null and st.?.mode & 0o111 != 0) '*' else 0,
        else => 0,
    };
}

const Widths = struct {
    inode: usize = 0,
    blocks: usize = 0,
    nlink: usize = 0,
    owner: usize = 0,
    group: usize = 0,
    author: usize = 0,
    major: usize = 0,
    minor: usize = 0,
    size: usize = 0,
    date: usize = 0,
    /// Some name is quoted, so the others are indented by one to line up.
    quoted: bool = false,
};
var widths: Widths = .{};

fn digits(n: u64) usize {
    var b: [24]u8 = undefined;
    return (std.fmt.bufPrint(&b, "{d}", .{n}) catch unreachable).len;
}

fn idWidth(name: ?[]const u8, id: u32) usize {
    return if (name) |n| columnsOf(n) else digits(id);
}
fn userName(id: u32) ?[]const u8 {
    return if (numeric) null else names.user(id);
}
fn groupName(id: u32) ?[]const u8 {
    return if (numeric) null else names.groupName(id);
}

/// Work out how wide each column of the coming output must be.
fn measure(files: []File) void {
    var b: [64]u8 = undefined;
    widths = .{};
    for (files) |f| {
        if (f.quoted) widths.quoted = true;
        widths.inode = @max(widths.inode, if (f.ino == 0) 1 else digits(f.ino));
        const s = f.st orelse {
            widths.blocks = @max(widths.blocks, 1);
            continue;
        };
        if (show_blocks) widths.blocks = @max(widths.blocks, scale(&b, s.blocks * 512, block_unit).len);
        if (format != .long) continue;
        widths.nlink = @max(widths.nlink, digits(s.nlink));
        if (show_owner) widths.owner = @max(widths.owner, idWidth(userName(s.uid), s.uid));
        if (show_author) widths.author = @max(widths.author, idWidth(userName(s.uid), s.uid));
        if (show_group) widths.group = @max(widths.group, idWidth(groupName(s.gid), s.gid));
        if (s.isDevice()) {
            widths.major = @max(widths.major, digits(s.rdev_major));
            widths.minor = @max(widths.minor, digits(s.rdev_minor));
            widths.size = @max(widths.size, widths.major + 2 + widths.minor);
        } else widths.size = @max(widths.size, scale(&b, s.size, size_unit).len);
    }
    if (format != .long and width == 0) widths.quoted = false;
    if (format == .one or format == .commas) widths.quoted = false;
    if (format == .one or format == .long) return;
    for (files) |*f| {
        var n = displayWidth(f.*);
        if (widths.quoted and !f.quoted) n += 1;
        if (show_inode) n += (if (format == .commas) digits(f.ino) else widths.inode) + 1;
        if (show_blocks) n += (if (format == .commas) scale(&b, if (f.st) |s| s.blocks * 512 else 0, block_unit).len else widths.blocks) + 1;
        if (suffixOf(f.kind, f.st) != 0) n += 1;
        if (context) n += if (format == .long) 0 else 2;
        f.cols = n;
    }
}

fn show(files: []File) void {
    if (files.len == 0) return;
    switch (format) {
        .long => for (files) |f| {
            long(f);
            out.byte(eol);
        },
        .one => for (files) |f| {
            _ = entry(f, 0);
            out.byte(eol);
        },
        .columns => if (width == 0) separated(files, ' ') else columns(files),
        .across => if (width == 0) separated(files, ' ') else across(files),
        .commas => separated(files, ','),
    }
}

/// Inode, blocks, name and indicator: everything outside the long format.
fn entry(f: File, col: usize) usize {
    var b: [64]u8 = undefined;
    if (show_inode) {
        const s = std.fmt.bufPrint(&b, "{d}", .{f.ino}) catch unreachable;
        out.right(if (f.ino == 0) "?" else s, if (format == .commas) 0 else widths.inode);
        out.byte(' ');
    }
    if (show_blocks) {
        const s = if (f.st) |s| scale(&b, s.blocks * 512, block_unit) else "?";
        out.right(s, if (format == .commas) 0 else widths.blocks);
        out.byte(' ');
    }
    if (context) out.write("? ");
    nameOf(f, col);
    const c = suffixOf(f.kind, f.st);
    if (c != 0) out.byte(c);
    return f.cols;
}

fn linkStart(path: []const u8) void {
    out.print("\x1b]8;;file://{s}", .{host});
    var b: [4096]u8 = undefined;
    const full = if (path.len > 0 and path[0] == '/') path else core.join(sys.getcwd(&b) catch "", path);
    for (full) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "/-_.~", c) != null) out.byte(c) else out.print("%{x:0>2}", .{c});
    }
    out.byte(7);
}

fn nameOf(f: File, col: usize) void {
    if (widths.quoted and !f.quoted) out.byte(' ');
    const c = colors.pick(f.name, f.kind, f.st, f.link_st, true);
    if (hyperlink) linkStart(if (f.from_args) f.name else core.join(dir_path, f.name));
    if (c) |x| colors.begin(x);
    if (dired) name_at.append(core.arena, out.position()) catch core.oom();
    quote.put(out, f.name, style, qopt);
    if (dired) name_at.append(core.arena, out.position()) catch core.oom();
    if (c != null) {
        colors.end();
        // A name that wraps would carry its background to the end of the line.
        if (width > 0 and format != .long and col / width != (col + f.cols -| 1) / width) out.write("\x1b[K");
    }
    if (hyperlink) out.write("\x1b]8;;\x07");
}

fn long(f: File) void {
    var b: [64]u8 = undefined;
    if (dired) out.write("  ");
    if (show_inode) {
        const s = std.fmt.bufPrint(&b, "{d}", .{f.ino}) catch unreachable;
        out.right(if (f.ino == 0) "?" else s, widths.inode);
        out.byte(' ');
    }
    if (show_blocks) {
        out.right(if (f.st) |s| scale(&b, s.blocks * 512, block_unit) else "?", widths.blocks);
        out.byte(' ');
    }
    if (f.st) |s| {
        out.byte(core.mode.letter(s.mode));
        out.write(&core.mode.text(s.mode));
        out.byte(' ');
        out.right(std.fmt.bufPrint(&b, "{d}", .{s.nlink}) catch unreachable, widths.nlink);
        out.byte(' ');
        if (show_owner) owner(userName(s.uid), s.uid, widths.owner);
        if (show_group) owner(groupName(s.gid), s.gid, widths.group);
        if (show_author) owner(userName(s.uid), s.uid, widths.author);
        if (context) out.write("? ");
        if (s.isDevice()) {
            const blank = widths.size - (widths.major + 2 + widths.minor);
            out.right(std.fmt.bufPrint(&b, "{d}", .{s.rdev_major}) catch unreachable, widths.major + blank);
            out.write(", ");
            out.right(std.fmt.bufPrint(&b, "{d}", .{s.rdev_minor}) catch unreachable, widths.minor);
        } else out.right(scale(&b, s.size, size_unit), widths.size);
        out.byte(' ');
        const t = timeOf(s);
        if (which == .btime and s.btime == null) {
            out.right("?", dateWidth());
        } else {
            // Recent means within the last half year and not in the future.
            const recent = t.order(now) != .gt and t.sec > now.sec - 31556952 / 2;
            core.time.strftime(out, if (recent) time_new else time_old, zone.tm(t));
        }
        out.byte(' ');
    } else {
        out.byte(switch (f.kind) {
            .dir => 'd',
            .link => 'l',
            .file => '-',
            .fifo => 'p',
            .char => 'c',
            .block => 'b',
            .socket => 's',
            .unknown => '?',
        });
        out.write("????????? ");
        out.right("?", widths.nlink);
        out.byte(' ');
        for ([_]bool{ show_owner, show_group, show_author }, [_]usize{ widths.owner, widths.group, widths.author }) |on, n| if (on) {
            out.left("?", @max(n, 1));
            out.byte(' ');
        };
        out.right("?", widths.size);
        out.byte(' ');
        out.right("?", dateWidth());
        out.byte(' ');
    }
    nameOf(f, 0);
    if (f.link) |t| {
        out.write(" -> ");
        const kind = if (f.link_st) |s| kindOf(s) else sys.Kind.unknown;
        const c = colors.ofTarget(t, f.link_st);
        if (c) |x| colors.begin(x);
        quote.put(out, t, style, qopt);
        if (c != null) colors.end();
        const i = suffixOf(kind, f.link_st);
        if (f.link_st != null and indicator != .slash and i != 0) out.byte(i);
    } else if (f.kind != .link) {
        const i = suffixOf(f.kind, f.st);
        if (i != 0) out.byte(i);
    }
}

/// Width of a recent date, for the placeholder of an unknown one.
fn dateWidth() usize {
    if (widths.date == 0) {
        var b: quote.Buf = .{};
        core.time.strftime(&b, time_new, zone.tm(.{ .sec = 0 }));
        widths.date = b.len;
    }
    return widths.date;
}

fn owner(name: ?[]const u8, n: u32, wide: usize) void {
    if (name) |s| {
        out.write(s);
        out.splat(' ', wide - columnsOf(s));
    } else {
        var b: [16]u8 = undefined;
        out.right(std.fmt.bufPrint(&b, "{d}", .{n}) catch unreachable, wide);
    }
    out.byte(' ');
}

fn separated(files: []const File, sep: u8) void {
    var pos: usize = 0;
    for (files, 0..) |f, i| {
        const n = if (width > 0) f.cols else 0;
        if (i > 0) {
            out.byte(sep);
            if (width == 0 or pos + n + 2 < width) {
                pos += 2;
                out.byte(' ');
            } else {
                pos = 0;
                out.byte(eol);
            }
        }
        _ = entry(f, pos);
        pos += n;
    }
    out.byte(eol);
}

/// Move from one column to another with tabs where they help.
fn indent(from0: usize, to: usize) void {
    var from = from0;
    while (from < to) {
        if (tabsize != 0 and to / tabsize > (from + 1) / tabsize) {
            out.byte('\t');
            from += tabsize - from % tabsize;
        } else {
            out.byte(' ');
            from += 1;
        }
    }
}

/// Find the most columns that fit; `result` receives their widths with spacing.
fn layout(files: []const File, by_columns: bool, result: *[]usize) usize {
    const most = @min(files.len, @max(1, width / 3 + @intFromBool(width % 3 != 0)));
    const a = mem.allocator();
    const arr = a.alloc(usize, most) catch core.oom();
    var cols = most;
    while (cols > 1) : (cols -= 1) {
        const c = arr[0..cols];
        @memset(c, 3);
        const rows = files.len / cols + @intFromBool(files.len % cols != 0);
        var total: usize = 3 * cols;
        for (files, 0..) |f, i| {
            const k = if (by_columns) i / rows else i % cols;
            const n = f.cols + @as(usize, if (k == cols - 1) 0 else 2);
            if (n > c[k]) {
                total += n - c[k];
                c[k] = n;
            }
            if (total >= width and i % 64 == 63) break;
        }
        if (total < width) break;
    }
    if (cols == 1) arr[0] = 3;
    result.* = arr[0..cols];
    return cols;
}

fn columns(files: []const File) void {
    var ws: []usize = undefined;
    const cols = layout(files, true, &ws);
    const rows = files.len / cols + @intFromBool(files.len % cols != 0);
    for (0..rows) |r| {
        var pos: usize = 0;
        var i = r;
        for (0..cols) |c| {
            const n = entry(files[i], pos);
            i += rows;
            if (i >= files.len) break;
            indent(pos + n, pos + ws[c]);
            pos += ws[c];
        }
        out.byte(eol);
    }
}

fn across(files: []const File) void {
    var ws: []usize = undefined;
    const cols = layout(files, false, &ws);
    var pos: usize = 0;
    var before: usize = 0;
    for (files, 0..) |f, i| {
        const c = i % cols;
        if (i > 0) {
            if (c == 0) {
                out.byte(eol);
                pos = 0;
            } else {
                indent(pos + before, pos + ws[c - 1]);
                pos += ws[c - 1];
            }
        }
        before = entry(f, pos);
    }
    out.byte(eol);
}

// ── Colour ──────────────────────────────────────────────────────────────────

const colors = struct {
    var on = false;
    var used = false;
    var left: []const u8 = "\x1b[";
    var right: []const u8 = "m";
    var end_code: ?[]const u8 = null;
    var codes = std.EnumArray(Code, []const u8).init(.{
        .rs = "0",     .no = "",      .fi = "",      .di = "01;34", .ln = "01;36", .pi = "33",    .so = "01;35",
        .bd = "01;33", .cd = "01;33", .mi = "",      .or_ = "",     .ex = "01;32", .do = "01;35", .su = "37;41",
        .sg = "30;43", .st = "37;44", .ow = "34;42", .tw = "30;42", .ca = "",      .mh = "",      .cl = "\x1b[K",
    });
    const Code = enum { rs, no, fi, di, ln, pi, so, bd, cd, mi, or_, ex, do, su, sg, st, ow, tw, ca, mh, cl };
    const Ext = struct { suffix: []const u8, code: []const u8 };
    var exts: std.ArrayListUnmanaged(Ext) = .empty;

    const terms = [_][]const u8{
        "Eterm", "ansi", "*color*", "con[0-9]*x[0-9]*", "cons25", "console", "cygwin", "*direct*", "dtterm", "gnome",
        "hurd", "jfbterm", "konsole", "kterm", "linux", "linux-c", "mlterm", "putty", "rxvt*", "screen*", "st",
        "terminator", "tmux*", "vt100", "vt220", "xterm*",
    };

    fn start() void {
        const v = core.getenv("LS_COLORS") orelse "";
        if (v.len == 0) {
            const ct = core.getenv("COLORTERM") orelse "";
            const term = core.getenv("TERM") orelse "";
            on = ct.len > 0;
            for (terms) |t| if (core.glob.match(t, term, .{})) {
                on = true;
            };
            return;
        }
        on = true;
        var i: usize = 0;
        while (i < v.len) {
            if (v[i] == ':') {
                i += 1;
                continue;
            }
            const star = v[i] == '*';
            if (star) i += 1;
            const key = text(v, &i, '=') orelse return bad();
            if (i >= v.len or v[i] != '=') return bad();
            i += 1;
            const val = text(v, &i, ':') orelse return bad();
            if (star) {
                exts.append(core.arena, .{ .suffix = key, .code = val }) catch core.oom();
                continue;
            }
            if (std.mem.eql(u8, key, "lc")) {
                left = val;
            } else if (std.mem.eql(u8, key, "rc")) {
                right = val;
            } else if (std.mem.eql(u8, key, "ec")) {
                end_code = val;
            } else if (std.mem.eql(u8, key, "or")) {
                codes.set(.or_, val);
            } else if (std.meta.stringToEnum(Code, key)) |c| {
                codes.set(c, val);
            } else {
                core.warn("unrecognized prefix: {f}", .{core.q(key)});
                return bad();
            }
        }
    }

    fn bad() void {
        core.warn("unparsable value for LS_COLORS environment variable", .{});
        on = false;
    }

    /// Text up to `stop`, with backslash and caret escapes undone.
    fn text(v: []const u8, i: *usize, stop: u8) ?[]const u8 {
        var r: std.ArrayListUnmanaged(u8) = .empty;
        while (i.* < v.len and v[i.*] != stop and v[i.*] != ':') {
            var c = v[i.*];
            i.* += 1;
            if (c == '\\') {
                if (i.* >= v.len) return null;
                c = v[i.*];
                i.* += 1;
                if (c >= '0' and c <= '7') {
                    var n: u8 = c - '0';
                    while (i.* < v.len and v[i.*] >= '0' and v[i.*] <= '7') : (i.* += 1) n = n *% 8 +% (v[i.*] - '0');
                    c = n;
                } else c = switch (c) {
                    'a' => 7,
                    'b' => 8,
                    'e' => 27,
                    'f' => 12,
                    'n' => 10,
                    'r' => 13,
                    't' => 9,
                    'v' => 11,
                    '?' => 127,
                    '_' => ' ',
                    else => c,
                };
            } else if (c == '^') {
                if (i.* >= v.len) return null;
                c = if (v[i.*] == '?') 127 else v[i.*] & 0x1f;
                i.* += 1;
            }
            r.append(core.arena, c) catch core.oom();
        }
        return r.items;
    }

    fn needsStat() bool {
        return on;
    }

    fn standard() bool {
        return std.mem.eql(u8, left, "\x1b[") and std.mem.eql(u8, right, "m");
    }

    fn set(c: Code) bool {
        const v = codes.get(c);
        return v.len > 0 and !std.mem.eql(u8, v, "0") and !std.mem.eql(u8, v, "00");
    }

    fn missing() ?[]const u8 {
        return if (set(.mi)) codes.get(.mi) else if (set(.or_)) codes.get(.or_) else null;
    }

    /// The colour of what a link points to, as shown after "->". GNU only looks at
    /// the target itself when a colour for links depends on it; otherwise the
    /// ending of its name decides.
    fn ofTarget(name: []const u8, target: ?Stat) ?[]const u8 {
        if (!on) return null;
        if (@intFromEnum(indicator) < @intFromEnum(Indicator.file_type) and !set(.or_) and !set(.mi) and !std.mem.eql(u8, codes.get(.ln), "target"))
            return pick(name, .file, null, null, false);
        var t = target orelse return missing();
        t.nlink = 1;
        return pick(name, kindOf(t), t, null, false);
    }

    /// The colour for a name, or null for none.
    fn pick(name: []const u8, kind: sys.Kind, st: ?Stat, target: ?Stat, is_name: bool) ?[]const u8 {
        if (!on) return null;
        const mode_ = if (st) |s| s.mode else 0;
        var c: Code = switch (kind) {
            .file => blk: {
                if (mode_ & S.ISUID != 0 and set(.su)) break :blk .su;
                if (mode_ & S.ISGID != 0 and set(.sg)) break :blk .sg;
                if (mode_ & 0o111 != 0 and set(.ex)) break :blk .ex;
                if (st != null and st.?.nlink > 1 and set(.mh)) break :blk .mh;
                break :blk .fi;
            },
            .dir => blk: {
                const sticky = mode_ & S.ISVTX != 0;
                const other = mode_ & 0o002 != 0;
                if (sticky and other and set(.tw)) break :blk .tw;
                if (other and set(.ow)) break :blk .ow;
                if (sticky and set(.st)) break :blk .st;
                break :blk .di;
            },
            .link => .ln,
            .fifo => .pi,
            .socket => .so,
            .block => .bd,
            .char => .cd,
            .unknown => .or_,
        };
        if (c == .fi) {
            var i = exts.items.len;
            while (i > 0) {
                i -= 1;
                const e = exts.items[i];
                if (name.len >= e.suffix.len and std.ascii.eqlIgnoreCase(name[name.len - e.suffix.len ..], e.suffix))
                    return if (e.code.len > 0) e.code else null;
            }
        }
        if (c == .ln and is_name) {
            if (target == null and set(.or_)) c = .or_ else if (std.mem.eql(u8, codes.get(.ln), "target")) {
                var t = target orelse return null;
                // How many names the target has says nothing about this one.
                t.nlink = 1;
                return pick(name, kindOf(t), t, null, false);
            }
        }
        const v = codes.get(c);
        return if (v.len > 0) v else null;
    }

    fn reset() void {
        if (end_code) |e| return out.write(e);
        out.write(left);
        out.write(codes.get(.rs));
        out.write(right);
    }

    fn begin(code: []const u8) void {
        if (!used) {
            used = true;
            reset();
        }
        out.write(left);
        out.write(code);
        out.write(right);
    }

    fn end() void {
        reset();
    }
};
