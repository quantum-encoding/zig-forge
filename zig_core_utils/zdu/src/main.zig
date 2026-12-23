//! zdu - add up the space files take, as GNU du does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const fs = core.fs;

pub const std_options = core.std_options;

const help =
    \\Usage: zdu [OPTION]... [FILE]...
    \\  or:  zdu [OPTION]... --files0-from=F
    \\Summarize device usage of the set of FILEs, recursively for directories.
    \\
    \\  -0, --null            end each output line with NUL, not newline
    \\  -a, --all             write counts for all files, not just directories
    \\  -A, --apparent-size   print apparent sizes rather than device usage; although
    \\                          the apparent size is usually smaller, it may be
    \\                          larger due to holes in ('sparse') files, internal
    \\                          fragmentation, indirect blocks, etc.
    \\  -B, --block-size=SIZE  scale sizes by SIZE before printing them; e.g.,
    \\                          '-BM' prints sizes in units of 1,048,576 bytes;
    \\                          see SIZE format below
    \\  -b, --bytes           equivalent to '--apparent-size --block-size=1'
    \\  -c, --total           produce a grand total
    \\  -D, --dereference-args  dereference only symlinks that are listed on the
    \\                          command line
    \\  -d, --max-depth=N     print the total for a directory (or file, with --all)
    \\                          only if it is N or fewer levels below the command
    \\                          line argument;  --max-depth=0 is the same as
    \\                          --summarize
    \\      --files0-from=F   summarize device usage of the NUL-terminated file
    \\                          names specified in file F; if F is -, then read
    \\                          names from standard input
    \\  -H                    equivalent to --dereference-args (-D)
    \\  -h, --human-readable  print sizes in human readable format (e.g., 1K 234M 2G)
    \\      --inodes          list inode usage information instead of block usage
    \\  -k                    like --block-size=1K
    \\  -L, --dereference     dereference all symbolic links
    \\  -l, --count-links     count sizes many times if hard linked
    \\  -m                    like --block-size=1M
    \\  -P, --no-dereference  don't follow any symbolic links (this is the default)
    \\  -S, --separate-dirs   for directories do not include size of subdirectories
    \\      --si              like -h, but use powers of 1000 not 1024
    \\  -s, --summarize       display only a total for each argument
    \\  -t, --threshold=SIZE  exclude entries smaller than SIZE if positive,
    \\                          or entries greater than SIZE if negative
    \\      --time            show time of the last modification of any file in the
    \\                          directory, or any of its subdirectories
    \\      --time=WORD       show time as WORD instead of modification time:
    \\                          atime, access, use, ctime or status
    \\      --time-style=STYLE  show times using STYLE, which can be:
    \\                          full-iso, long-iso, iso, or +FORMAT;
    \\                          FORMAT is interpreted like in 'date'
    \\  -X, --exclude-from=FILE  exclude files that match any pattern in FILE
    \\      --exclude=PATTERN  exclude files that match PATTERN
    \\  -x, --one-file-system  skip directories on different file systems
    \\      --help            display this help and exit
    \\      --version         output version information and exit
    \\
    \\Display values are in units of the first available SIZE from --block-size,
    \\and the DU_BLOCK_SIZE, BLOCK_SIZE and BLOCKSIZE environment variables.
    \\Otherwise, units default to 1024 bytes (or 512 if POSIXLY_CORRECT is set).
    \\
    \\The SIZE argument is an integer and optional unit (example: 10K is 10*1024).
    \\Units are K,M,G,T,P,E,Z,Y,R,Q (powers of 1024) or KB,MB,... (powers of 1000).
    \\Binary prefixes can be used, too: KiB=K, MiB=M, and so on.
    \\
    \\On a terminal, names with control characters are shown quoted.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zdu", help, run);
}

const Id = struct { dev: u64, ino: u64 };
const Which = enum { modify, access, change };

/// What is known of a file or of everything below a directory.
const Sum = struct {
    bytes: u64 = 0,
    count: u64 = 0,
    time: ?sys.Time = null,

    fn add(a: *Sum, b: Sum) void {
        a.bytes +|= b.bytes;
        a.count +|= b.count;
        if (b.time) |t| if (a.time == null or a.time.?.order(t) == .lt) {
            a.time = t;
        };
    }
};

const Du = struct {
    all: bool = false,
    apparent: bool = false,
    inodes: bool = false,
    count_links: bool = false,
    separate: bool = false,
    one_fs: bool = false,
    follow: fs.Follow = .never,
    depth: u64 = std.math.maxInt(u64),
    units: fs.Units = undefined,
    limit: i64 = std.math.minInt(i64),
    end: u8 = '\n',
    time: ?Which = null,
    style: []const u8 = "%Y-%m-%d %H:%M",
    zone: core.time.Zone = undefined,
    exclude: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Look every file up, not only those with several links: with more than one
    /// operand or with links followed, one can turn up twice.
    remember_all: bool = false,

    seen: std.AutoHashMapUnmanaged(Id, void) = .empty,
    /// For each open level: its own files, and what its directories came to.
    own: std.ArrayListUnmanaged(Sum) = .empty,
    below: std.ArrayListUnmanaged(Sum) = .empty,
    total: Sum = .{},
    ok: bool = true,

    fn excluded(d: *const Du, path: []const u8) bool {
        for (d.exclude.items) |p| {
            if (core.glob.match(p, path, .{ .utf8 = core.utf8 })) return true;
            // A pattern also matches the end of a path from any slash on.
            for (path, 0..) |c, i| if (c == '/' and i + 1 < path.len and path[i + 1] != '/')
                if (core.glob.match(p, path[i + 1 ..], .{ .utf8 = core.utf8 })) return true;
        }
        return false;
    }

    /// Whether this is the first sight of a file, as far as that matters.
    fn first(d: *Du, st: sys.Stat) bool {
        if (d.count_links) return true;
        if (!d.remember_all and (st.isDir() or st.nlink < 2)) return true;
        const e = d.seen.getOrPut(core.arena, .{ .dev = st.dev(), .ino = st.ino }) catch core.oom();
        return !e.found_existing;
    }

    fn sumOf(d: *const Du, st: sys.Stat) Sum {
        const bytes = if (!d.apparent) st.blocks * 512 else if (st.isReg() or st.isLink()) st.size else 0;
        return .{ .bytes = bytes, .count = 1, .time = if (d.time) |w| switch (w) {
            .modify => st.mtime,
            .access => st.atime,
            .change => st.ctime,
        } else null };
    }

    fn operand(d: *Du, name: []const u8) void {
        var w: fs.Walk = .{ .operands = &.{name}, .recurse = true, .follow = d.follow };
        var dev: u64 = 0;
        while (w.next()) |e| {
            switch (e.kind) {
                .no_stat => {
                    d.failed(e.err, "cannot access {f}", e.path);
                    continue;
                },
                .post => {
                    d.leave(e, d.sumOf(e.st), true);
                    continue;
                },
                .unreadable => {
                    d.failed(e.err, "cannot read directory {f}", e.path);
                    // Its own size is known, so that counts.
                    d.leave(e, d.sumOf(e.st), true);
                    continue;
                },
                .node, .pre, .cycle => {},
            }
            if (e.level == 0) dev = e.st.dev();
            if (d.excluded(e.path)) {
                w.skip();
                continue;
            }
            if (e.followed and e.st.isLink()) {
                d.failed(error.ENOENT, "cannot access {f}", e.path);
                continue;
            }
            if ((d.one_fs and e.st.dev() != dev) or !d.first(e.st)) {
                w.skip();
                continue;
            }
            switch (e.kind) {
                .pre => d.open(e.level + 1),
                .cycle => if (d.follow != .always and !fs.isMounted(e.st)) {
                    fs.warnCycle(e.path);
                    d.ok = false;
                },
                else => d.leave(e, d.sumOf(e.st), false),
            }
        }
    }

    fn failed(d: *Du, e: sys.Error, comptime fmt: []const u8, path: []const u8) void {
        core.fail(e, fmt, .{core.qa(path)});
        d.ok = false;
    }

    /// Start a level afresh.
    fn open(d: *Du, level: usize) void {
        while (d.own.items.len <= level) {
            d.own.append(core.arena, .{}) catch core.oom();
            d.below.append(core.arena, .{}) catch core.oom();
        }
        d.own.items[level] = .{};
        d.below.items[level] = .{};
    }

    /// Count a file, or a directory whose contents have been counted.
    fn leave(d: *Du, e: fs.Walk.Entry, self: Sum, dir: bool) void {
        const l = e.level;
        if (l == 0) d.open(0);
        var show = self;
        if (dir) {
            const inside = d.own.items[l + 1];
            const deeper = d.below.items[l + 1];
            show.add(inside);
            if (!d.separate) show.add(deeper);
            d.below.items[l].add(inside);
            d.below.items[l].add(deeper);
        }
        if (!(d.separate and dir)) d.own.items[l].add(self);
        d.total.add(self);
        if (!((dir or d.all) and l <= d.depth) and l != 0) return;
        const v = if (d.inodes) show.count else show.bytes;
        if (if (d.limit < 0) d.limit == std.math.minInt(i64) or v <= @abs(d.limit) else v >= d.limit)
            d.print(show, fs.shown(e.path));
    }

    fn print(d: *Du, s: Sum, name: []const u8) void {
        const o = core.out;
        var b: [64]u8 = undefined;
        if (d.inodes and !d.units.scale) o.print("{d}", .{s.count}) else o.write(d.units.show(&b, if (d.inodes) s.count else s.bytes));
        if (d.time != null) {
            o.byte('\t');
            if (s.time) |t| {
                var text: core.quote.Buf = .{};
                core.time.strftime(&text, d.style, d.zone.tm(t));
                o.write(text.text());
            } else o.byte('0');
        }
        o.byte('\t');
        o.write(name);
        o.byte(d.end);
    }
};

/// A depth. Below zero nothing but the operands is shown, as with zero.
fn number(v: []const u8) ?u64 {
    const t = std.mem.trimStart(u8, v, " \t");
    const n = std.fmt.parseInt(i64, t, 10) catch return null;
    if (std.mem.indexOfScalar(u8, t, '_') != null) return null;
    return @intCast(@max(n, 0));
}

fn threshold(v: []const u8, short: bool) i64 {
    const opt: []const u8 = if (short) "-t" else "--threshold";
    const minus = v.len > 0 and v[0] == '-';
    const d = if (v.len > 0 and (v[0] == '-' or v[0] == '+')) v[1..] else v;
    const n = core.size.parse(d, &.{}) catch |e| switch (e) {
        error.Overflow => core.die(1, "{s} argument {f} too large", .{ opt, core.q(v) }),
        error.Suffix => core.die(1, "invalid suffix in {s} argument {f}", .{ opt, core.q(v) }),
        error.Invalid => core.die(1, "invalid {s} argument {f}", .{ opt, core.q(v) }),
    };
    if (n == 0 and minus) core.die(1, "invalid {s} argument '-0'", .{"--threshold"});
    const s = std.math.cast(i64, n) orelse core.die(1, "{s} argument {f} too large", .{ opt, core.q(v) });
    return if (minus) -s else s;
}

fn timeStyle(v0: []const u8) []const u8 {
    var v = v0;
    while (std.mem.startsWith(u8, v, "posix-")) v = v[6..];
    if (v.len > 0 and v[0] == '+') return v[1..];
    const table = [_][2][]const u8{
        .{ "full-iso", "%Y-%m-%d %H:%M:%S.%N %z" }, .{ "long-iso", "%Y-%m-%d %H:%M" }, .{ "iso", "%Y-%m-%d" },
    };
    if (v.len > 0) for (table) |t| if (std.mem.startsWith(u8, t[0], v)) return t[1];
    core.warn("{s} argument {f} for {f}", .{ if (v.len == 0) "ambiguous" else "invalid", core.q(v), core.q("time style") });
    core.errOut().write("Valid arguments are:\n  - 'full-iso'\n  - 'long-iso'\n  - 'iso'\n");
    core.usage(1);
}

fn run(args: []const []const u8) u8 {
    const O = enum {
        all, apparent, block, bytes, k, total, deref, deref_args, no_deref, depth, files0, human, inodes, links, m, null,
        separate, si, one_fs, summary, threshold, time, style, exclude, exclude_from, help, version,
    };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .all, .s = 'a', .l = "all" },
        .{ .id = .apparent, .s = 'A', .l = "apparent-size" },
        .{ .id = .block, .s = 'B', .l = "block-size", .arg = .required },
        .{ .id = .bytes, .s = 'b', .l = "bytes" },
        .{ .id = .links, .s = 'l', .l = "count-links" },
        .{ .id = .deref, .s = 'L', .l = "dereference" },
        .{ .id = .deref_args, .s = 'D', .l = "dereference-args" },
        .{ .id = .deref_args, .s = 'H' },
        .{ .id = .exclude, .l = "exclude", .arg = .required },
        .{ .id = .exclude_from, .s = 'X', .l = "exclude-from", .arg = .required },
        .{ .id = .files0, .l = "files0-from", .arg = .required },
        .{ .id = .human, .s = 'h', .l = "human-readable" },
        .{ .id = .inodes, .l = "inodes" },
        .{ .id = .k, .s = 'k' },
        .{ .id = .m, .s = 'm' },
        .{ .id = .si, .l = "si" },
        .{ .id = .depth, .s = 'd', .l = "max-depth", .arg = .required },
        .{ .id = .null, .s = '0', .l = "null" },
        .{ .id = .no_deref, .s = 'P', .l = "no-dereference" },
        .{ .id = .one_fs, .s = 'x', .l = "one-file-system" },
        .{ .id = .separate, .s = 'S', .l = "separate-dirs" },
        .{ .id = .summary, .s = 's', .l = "summarize" },
        .{ .id = .total, .s = 'c', .l = "total" },
        .{ .id = .threshold, .s = 't', .l = "threshold", .arg = .required },
        .{ .id = .time, .l = "time", .arg = .optional },
        .{ .id = .style, .l = "time-style", .arg = .required },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var d: Du = .{};
    d.units = .fromEnv("DU_BLOCK_SIZE");
    var good = true;
    var summary = false;
    var total = false;
    var depth: ?u64 = null;
    var style: ?[]const u8 = null;
    var from: ?[]const u8 = null;
    while (p.next()) |x| switch (x.id) {
        .all => d.all = true,
        .apparent => d.apparent = true,
        .bytes => {
            d.apparent = true;
            d.units = .{ .block = 1 };
        },
        .block => d.units = .parseOrDie(x.value.?, if (x.short) "-B" else "--block-size"),
        .k => d.units = .{ .block = 1024 },
        .m => d.units = .{ .block = 1 << 20 },
        .human => d.units = .human,
        .si => d.units = .human_si,
        .null => d.end = 0,
        .total => total = true,
        .links => d.count_links = true,
        .separate => d.separate = true,
        .summary => summary = true,
        .one_fs => d.one_fs = true,
        .inodes => d.inodes = true,
        .deref => d.follow = .always,
        .deref_args => d.follow = .operands,
        .no_deref => d.follow = .never,
        .depth => depth = number(x.value.?) orelse bad: {
            core.warn("invalid maximum depth {f}", .{core.q(x.value.?)});
            good = false;
            break :bad null;
        },
        .threshold => d.limit = threshold(x.value.?, x.short),
        .time => d.time = if (x.value) |v| core.opts.choice(Which, "--time", v, &.{
            .{ "atime", .access }, .{ "access", .access }, .{ "use", .access }, .{ "ctime", .change }, .{ "status", .change },
        }, 1) else .modify,
        .style => style = x.value,
        .exclude => d.exclude.append(core.arena, x.value.?) catch core.oom(),
        .exclude_from => {
            const text = (if (std.mem.eql(u8, x.value.?, "-")) core.input.readAll(0) else core.input.readFile(x.value.?)) catch |e| {
                core.fail(e, "{f}", .{core.qf(x.value.?)});
                good = false;
                continue;
            };
            var it = std.mem.splitScalar(u8, text, '\n');
            while (it.next()) |l| if (l.len > 0) d.exclude.append(core.arena, l) catch core.oom();
        },
        .files0 => from = x.value,
        .help => core.help(),
        .version => core.version(),
    };
    if (!good) core.usage(1);
    if (d.all and summary) core.usageErr(1, "cannot both summarize and show all entries", .{});
    if (summary) if (depth) |n| {
        if (n > 0) core.usageErr(1, "warning: summarizing conflicts with --max-depth={d}", .{n});
        core.warn("warning: summarizing is the same as using --max-depth=0", .{});
    };
    if (summary) depth = 0;
    if (depth) |n| d.depth = n;
    if (d.inodes and d.apparent) core.warn("warning: options --apparent-size and -b are ineffective with --inodes", .{});
    if (d.time != null) {
        d.zone = .local();
        if (style orelse core.getenv("TIME_STYLE")) |v| {
            // What the variable says for ls alone does not stop du.
            if (style != null or !std.mem.eql(u8, v, "locale")) d.style = timeStyle(v);
        }
    }

    const files = p.operands.items;
    if (from) |f| {
        if (files.len > 0) {
            core.warn("extra operand {f}", .{core.q(files[0])});
            core.errOut().write("file operands cannot be combined with --files0-from\n");
            core.usage(1);
        }
        d.remember_all = true;
        listed(&d, f);
    } else {
        const list: []const []const u8 = if (files.len == 0) &.{"."} else files;
        d.remember_all = list.len > 1 or d.follow == .always;
        for (list) |f| {
            if (f.len == 0) {
                core.warn("invalid zero-length file name", .{});
                d.ok = false;
            } else d.operand(f);
        }
    }
    if (total) d.print(d.total, "total");
    return if (d.ok) 0 else 1;
}

/// Names from a file, each ending in NUL.
fn listed(d: *Du, path: []const u8) void {
    const input = std.mem.eql(u8, path, "-");
    const fd: sys.fd_t = if (input) 0 else sys.open(path, .{}) catch |e|
        core.dieErr(1, e, "cannot open {f} for reading", .{core.qa(path)});
    var lines: core.input.Lines = .init(fd, 0);
    var n: usize = 0;
    while (lines.next() catch |e| {
        core.fail(e, "{f}: read error", .{core.qf(path)});
        d.ok = false;
        return;
    }) |l| {
        n += 1;
        if (l.text.len == 0) {
            core.warn("{f}:{d}: invalid zero-length file name", .{ core.qf(path), n });
            d.ok = false;
        } else if (input and std.mem.eql(u8, l.text, "-")) {
            core.warn("when reading file names from stdin, no file name of {f} allowed", .{core.qa("-")});
            d.ok = false;
        } else d.operand(core.dupe(l.text));
    }
}
