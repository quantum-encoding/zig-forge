//! zfind - search a directory tree, as GNU find does.
//!
//! The walk goes through directory handles: -delete and -execdir act on the entry
//! that was examined, whatever happens to its path meanwhile. File metadata is read
//! only when an expression needs more than the name and type.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const S = sys.S;
const out = core.out;

pub const std_options = core.std_options;

const help =
    \\Usage: zfind [-H] [-L] [-P] [path...] [expression]
    \\
    \\Default path is the current directory; default expression is -print.
    \\Expression may consist of: operators, options, tests, and actions.
    \\
    \\Operators (decreasing precedence; -and is implicit where no others are given):
    \\      ( EXPR )   ! EXPR   -not EXPR   EXPR1 -a EXPR2   EXPR1 -and EXPR2
    \\      EXPR1 -o EXPR2   EXPR1 -or EXPR2   EXPR1 , EXPR2
    \\
    \\Positional options (always true):
    \\      -daystart -follow -regextype
    \\
    \\Global options (always true, specified before other expressions):
    \\      -depth -maxdepth LEVELS -mindepth LEVELS -mount -noleaf -xdev
    \\      -ignore_readdir_race -noignore_readdir_race -warn -nowarn
    \\
    \\Tests (N can be +N or -N or N):
    \\      -amin N -anewer FILE -atime N -cmin N -cnewer FILE -ctime N -empty
    \\      -false -fstype TYPE -gid N -group NAME -ilname PATTERN -iname PATTERN
    \\      -inum N -iwholename PATTERN -iregex PATTERN -links N -lname PATTERN
    \\      -mmin N -mtime N -name PATTERN -newer FILE -newerXY FILE -nouser
    \\      -nogroup -path PATTERN -perm [-/]MODE -regex PATTERN -readable
    \\      -writable -executable -samefile FILE -size N[bcwkMG] -true
    \\      -type [bcdpflsD] -uid N -used N -user NAME -wholename PATTERN
    \\      -xtype [bcdpfls]
    \\
    \\Actions:
    \\      -delete -print0 -printf FORMAT -fprintf FILE FORMAT -print
    \\      -fprint0 FILE -fprint FILE -ls -fls FILE -prune -quit
    \\      -exec COMMAND ; -exec COMMAND {} + -ok COMMAND ;
    \\      -execdir COMMAND ; -execdir COMMAND {} + -okdir COMMAND ;
    \\
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zfind", help, run);
}

// ── Expressions ─────────────────────────────────────────────────────────────

/// A number test: "+N" more than, "-N" less than, "N" exactly.
const Num = struct {
    cmp: std.math.Order,
    n: u64,

    fn holds(c: Num, v: u64) bool {
        return std.math.order(v, c.n) == c.cmp;
    }
};

const Which = enum { atime, btime, ctime, mtime };

const Exec = struct {
    /// Words of the command; for "+" without the final {}.
    argv: []const []const u8,
    batch: bool = false,
    in_dir: bool = false,
    ask: bool = false,
    /// Paths waiting for a "+" command, and their total size.
    pending: std.ArrayListUnmanaged([]const u8) = .empty,
    bytes: usize = 0,
};

const Stream = struct { o: *core.Out, name: []const u8 };

const Expr = union(enum) {
    yes,
    no,
    not: *Expr,
    both: [2]*Expr,
    either: [2]*Expr,
    list: [2]*Expr,
    name: struct { pat: []const u8, fold: bool, whole: bool },
    lname: struct { pat: []const u8, fold: bool },
    regex: *core.regex.Regex,
    kind: struct { mask: u16, followed: bool },
    size: struct { c: Num, unit: u64 },
    empty,
    perm: struct { bits: u32, dir_bits: u32, how: enum { exact, all, any } },
    uid: Num,
    gid: Num,
    nouser,
    nogroup,
    links: Num,
    inum: Num,
    same: sys.Stat,
    newer: struct { which: Which, t: sys.Time },
    /// Age in `unit` seconds before `origin`.
    age: struct { which: Which, c: Num, unit: i64, origin: sys.Time },
    used: Num,
    access: sys.Access,
    fstype: []const u8,
    print: struct { to: Stream, end: u8 },
    printf: struct { to: Stream, parts: []const Part },
    ls: Stream,
    exec: *Exec,
    delete,
    prune,
    quit,
};

const Part = union(enum) {
    text: []const u8,
    field: struct { c: u8, sub: u8 = 0, flags: []const u8, width: usize, precision: ?usize },
    /// \c: stop printing and flush.
    stop,
};

const Entry = struct {
    /// Path as printed.
    path: []const u8,
    /// Length of the starting point within `path`.
    root_len: usize,
    /// Handle and name through which the file is reached.
    dir: sys.fd_t,
    name: []const u8,
    kind: sys.Kind,
    depth: usize,
    st: ?sys.Stat = null,
    failed: bool = false,
    prune: bool = false,

    fn stat(e: *Entry) ?sys.Stat {
        if (e.st == null and !e.failed) {
            e.st = look(e.dir, e.name, e.depth == 0) catch |x| {
                e.failed = true;
                problem(x, e.path);
                return null;
            };
        }
        return e.st;
    }

    fn base(e: *const Entry) []const u8 {
        return core.copy.baseName(e.path);
    }
};

var follow: enum { never, args, always } = .never;
var min_depth: usize = 0;
var max_depth: usize = std.math.maxInt(usize);
var depth_first = false;
var one_fs = false;
var status: u8 = 0;
var quitting = false;
var names: core.users.Names = .{};
var zone: core.time.Zone = undefined;
var execs: std.ArrayListUnmanaged(*Exec) = .empty;
var streams: std.ArrayListUnmanaged(Stream) = .empty;

fn problem(e: anyerror, where: []const u8) void {
    core.fail(e, "{f}", .{core.qa(where)});
    status = 1;
}

/// Metadata as -P, -H or -L call for; a link that leads nowhere counts as itself.
fn look(dir: sys.fd_t, name: []const u8, top: bool) sys.Error!sys.Stat {
    if (follow == .always or (follow == .args and top)) {
        return sys.statAt(dir, name, .follow) catch |e| switch (e) {
            error.ENOENT, error.ELOOP, error.ENOTDIR => sys.statAt(dir, name, .nofollow),
            else => e,
        };
    }
    return sys.statAt(dir, name, .nofollow);
}

// ── Parsing ─────────────────────────────────────────────────────────────────

const Parser = struct {
    args: []const []const u8,
    i: usize = 0,
    acts: bool = false,
    deletes: bool = false,
    prunes: bool = false,
    depth_given: bool = false,
    syntax: core.regex.Syntax = .emacs,
    start: sys.Time,
    warned: bool = false,

    fn make(_: *Parser, e: Expr) *Expr {
        const p = &core.alloc(Expr, 1)[0];
        p.* = e;
        return p;
    }

    fn peek(p: *Parser) ?[]const u8 {
        return if (p.i < p.args.len) p.args[p.i] else null;
    }

    fn is(p: *Parser, words: []const []const u8) bool {
        const a = p.peek() orelse return false;
        for (words) |w| if (std.mem.eql(u8, a, w)) return true;
        return false;
    }

    fn list(p: *Parser) *Expr {
        var l = p.either();
        while (p.is(&.{","})) {
            p.i += 1;
            p.need(",");
            l = p.make(.{ .list = .{ l, p.either() } });
        }
        return l;
    }

    fn need(p: *Parser, op: []const u8) void {
        if (p.peek() == null or p.is(&.{")"})) core.die(1, "expected an expression after '{s}'", .{op});
    }

    fn either(p: *Parser) *Expr {
        var l = p.both();
        while (p.is(&.{ "-o", "-or" })) {
            const op = p.args[p.i];
            p.i += 1;
            p.need(op);
            l = p.make(.{ .either = .{ l, p.both() } });
        }
        return l;
    }

    fn both(p: *Parser) *Expr {
        var l = p.unary();
        while (p.peek()) |a| {
            if (p.is(&.{ "-o", "-or", ",", ")" })) break;
            if (p.is(&.{ "-a", "-and" })) {
                p.i += 1;
                p.need(a);
            }
            l = p.make(.{ .both = .{ l, p.unary() } });
        }
        return l;
    }

    fn unary(p: *Parser) *Expr {
        const a = p.peek() orelse unreachable;
        if (p.is(&.{ "!", "-not" })) {
            p.i += 1;
            p.need(a);
            return p.make(.{ .not = p.unary() });
        }
        if (p.is(&.{"("})) {
            p.i += 1;
            if (p.is(&.{")"})) core.die(1, "invalid expression; empty parentheses are not allowed.", .{});
            if (p.peek() == null) p.unclosed();
            const e = p.list();
            if (!p.is(&.{")"})) p.unclosed();
            p.i += 1;
            return e;
        }
        if (p.is(&.{ "-a", "-and", "-o", "-or", "," }))
            core.die(1, "invalid expression; you have used a binary operator '{s}' with nothing before it.", .{a});
        if (p.is(&.{")"})) core.die(1, "you have too many ')'", .{});
        if (a.len == 0 or a[0] != '-') {
            core.warn("paths must precede expression: `{s}'", .{a});
            if (sys.lstat(a)) |_| core.warn("possible unquoted pattern after predicate `{s}'?", .{p.args[p.i -| 2]}) else |_| {}
            core.exit(1);
        }
        p.i += 1;
        return p.make(p.primary(a));
    }

    fn unclosed(_: *Parser) noreturn {
        core.die(1, "invalid expression; I was expecting to find a ')' somewhere but did not see one.", .{});
    }

    fn arg(p: *Parser, pred: []const u8) []const u8 {
        if (p.i >= p.args.len) core.die(1, "missing argument to `{s}'", .{pred});
        p.i += 1;
        return p.args[p.i - 1];
    }

    fn number(s: []const u8) ?Num {
        if (s.len == 0) return null;
        const c: std.math.Order = switch (s[0]) {
            '+' => .gt,
            '-' => .lt,
            else => .eq,
        };
        const d = if (c == .eq) s else s[1..];
        for (d) |x| if (!std.ascii.isDigit(x)) return null;
        return .{ .cmp = c, .n = std.fmt.parseInt(u64, d, 10) catch return null };
    }

    fn global(p: *Parser, name: []const u8) void {
        // These hold for the whole command wherever they stand.
        if (p.i > 1 and !p.warned) for (p.args[0 .. p.i - 1]) |x| {
            const g = [_][]const u8{ "-maxdepth", "-mindepth", "-depth", "-d", "-xdev", "-mount", "-noleaf", "-warn", "-nowarn", "-daystart", "-follow", "-regextype", "-ignore_readdir_race", "-noignore_readdir_race" };
            var known = x.len == 0 or x[0] != '-' or (x.len > 1 and std.ascii.isDigit(x[1]));
            for (g) |y| if (std.mem.eql(u8, x, y)) {
                known = true;
            };
            if (!known) {
                if (sys.isatty(0)) core.warn("warning: you have specified the global option {s} after the argument {s}, but global options are not positional, i.e., {s} affects tests specified before it as well as those specified after it.  Please specify global options before other arguments.", .{ name, x, name });
                p.warned = true;
                return;
            }
        };
    }

    fn reference(p: *Parser, pred: []const u8) sys.Stat {
        const f = p.arg(pred);
        return look(sys.cwd, f, true) catch |e| core.dieErr(1, e, "{f}", .{core.qa(f)});
    }

    fn stream(_: *Parser, f: []const u8) Stream {
        for (streams.items) |s| if (std.mem.eql(u8, s.name, f)) return s;
        if (std.mem.eql(u8, f, "/dev/stdout")) return .{ .o = out, .name = f };
        const fd = sys.open(f, .{ .mode = .w, .create = true, .trunc = true }) catch |e| core.dieErr(1, e, "{f}", .{core.qa(f)});
        const o = &core.alloc(core.Out, 1)[0];
        o.* = .init(fd, core.alloc(u8, 32768));
        streams.append(core.arena, .{ .o = o, .name = f }) catch core.oom();
        return .{ .o = o, .name = f };
    }

    fn kinds(p: *Parser, pred: []const u8) u16 {
        const s = p.arg(pred);
        var mask: u16 = 0;
        var i: usize = 0;
        while (i < s.len) {
            const k: sys.Kind = switch (s[i]) {
                'b' => .block,
                'c' => .char,
                'd' => .dir,
                'p' => .fifo,
                'f' => .file,
                'l' => .link,
                's' => .socket,
                else => core.die(1, "Unknown argument to {s}: {c}", .{ pred, s[i] }),
            };
            const bit = @as(u16, 1) << @intFromEnum(k);
            if (mask & bit != 0) core.die(1, "Duplicate file type '{c}' in the argument list to {s}.", .{ s[i], pred });
            mask |= bit;
            i += 1;
            if (i == s.len) break;
            if (s[i] != ',') core.die(1, "Must separate multiple arguments to {s} using: ','", .{pred});
            i += 1;
            if (i == s.len) core.die(1, "Last file type in list argument to {s} is missing, i.e., list is ending on: ','", .{pred});
        }
        if (mask == 0) core.die(1, "Arguments to {s} should contain at least one letter", .{pred});
        return mask;
    }

    fn command(p: *Parser, pred: []const u8, in_dir: bool, asks: bool) Expr {
        const from = p.i;
        const x = &core.alloc(Exec, 1)[0];
        x.* = .{ .argv = &.{}, .in_dir = in_dir, .ask = asks };
        while (p.i < p.args.len) : (p.i += 1) {
            const a = p.args[p.i];
            if (std.mem.eql(u8, a, ";")) {
                x.argv = p.args[from..p.i];
                p.i += 1;
                break;
            }
            if (!asks and std.mem.eql(u8, a, "+") and p.i > from and std.mem.eql(u8, p.args[p.i - 1], "{}")) {
                x.argv = p.args[from .. p.i - 1];
                x.batch = true;
                p.i += 1;
                for (x.argv) |w| if (std.mem.indexOf(u8, w, "{}") != null)
                    core.die(1, "Only one instance of {{}} is supported with -exec{s} ... +", .{if (in_dir) "dir" else ""});
                break;
            }
        } else core.die(1, "missing argument to `{s}'", .{pred});
        if (x.argv.len == 0) core.die(1, "invalid argument `;' to `{s}'", .{pred});
        if (in_dir) {
            // A relative PATH element would run programs from the tree searched.
            var it = std.mem.splitScalar(u8, core.getenv("PATH") orelse "", ':');
            while (it.next()) |d| if (d.len == 0 or d[0] != '/')
                {
                if (d.len == 0 or std.mem.eql(u8, d, "."))
                    core.die(1, "The current directory is included in the PATH environment variable, which is insecure in combination with the -execdir action of find.  Please remove the current directory from your $PATH (that is, remove \".\", doubled colons, or leading or trailing colons)", .{});
                core.die(1, "The relative path {f} is included in the PATH environment variable, which is insecure in combination with the -execdir action of find.  Please remove that entry from $PATH", .{core.q(d)});
            };
        }
        p.acts = true;
        execs.append(core.arena, x) catch core.oom();
        return .{ .exec = x };
    }

    fn pattern(p: *Parser, pred: []const u8, fold: bool) Expr {
        const s = p.arg(pred);
        const r = &core.alloc(core.regex.Regex, 1)[0];
        r.* = core.regex.Regex.compile(core.arena, s, .{ .syntax = p.syntax, .icase = fold, .utf8 = core.utf8 }) catch |e|
            core.die(1, "failed to compile regular expression {f}: {s}", .{ core.q(s), core.regex.message(e) });
        return .{ .regex = r };
    }

    fn primary(p: *Parser, a: []const u8) Expr {
        const eq = struct {
            fn f(x: []const u8, l: []const []const u8) bool {
                for (l) |y| if (std.mem.eql(u8, x, y)) return true;
                return false;
            }
        }.f;
        if (eq(a, &.{ "--help", "-help" })) core.help();
        if (eq(a, &.{ "--version", "-version" })) core.version();
        if (eq(a, &.{"-true"})) return .yes;
        if (eq(a, &.{"-false"})) return .no;
        if (eq(a, &.{ "-noleaf", "-ignore_readdir_race", "-noignore_readdir_race", "-warn", "-nowarn" })) return .yes;
        if (eq(a, &.{"-name"})) return .{ .name = .{ .pat = p.arg(a), .fold = false, .whole = false } };
        if (eq(a, &.{"-iname"})) return .{ .name = .{ .pat = p.arg(a), .fold = true, .whole = false } };
        if (eq(a, &.{ "-path", "-wholename" })) return .{ .name = .{ .pat = p.arg(a), .fold = false, .whole = true } };
        if (eq(a, &.{ "-ipath", "-iwholename" })) return .{ .name = .{ .pat = p.arg(a), .fold = true, .whole = true } };
        if (eq(a, &.{"-lname"})) return .{ .lname = .{ .pat = p.arg(a), .fold = false } };
        if (eq(a, &.{"-ilname"})) return .{ .lname = .{ .pat = p.arg(a), .fold = true } };
        if (eq(a, &.{"-regex"})) return p.pattern(a, false);
        if (eq(a, &.{"-iregex"})) return p.pattern(a, true);
        if (eq(a, &.{"-regextype"})) {
            const t = p.arg(a);
            if (eq(t, &.{ "findutils-default", "emacs" })) {
                p.syntax = .emacs;
            } else if (eq(t, &.{ "ed", "grep", "posix-basic", "posix-minimal-basic", "sed" })) {
                p.syntax = .basic;
            } else if (eq(t, &.{ "gnu-awk", "posix-awk", "awk", "posix-egrep", "egrep", "posix-extended" })) {
                p.syntax = .extended;
            } else core.die(1, "Unknown regular expression type {f}; valid types are 'findutils-default', 'ed', 'emacs', 'gnu-awk', 'grep', 'posix-awk', 'awk', 'posix-basic', 'posix-egrep', 'egrep', 'posix-extended', 'posix-minimal-basic', 'sed'.", .{core.q(t)});
            return .yes;
        }
        if (eq(a, &.{"-type"})) return .{ .kind = .{ .mask = p.kinds(a), .followed = false } };
        if (eq(a, &.{"-xtype"})) return .{ .kind = .{ .mask = p.kinds(a), .followed = true } };
        if (eq(a, &.{ "-maxdepth", "-mindepth" })) {
            const v = p.arg(a);
            const n = std.fmt.parseInt(u31, v, 10) catch core.die(1, "Expected a positive decimal integer argument to {s}, but got {f}", .{ a, core.q(v) });
            if (a[2] == 'a') max_depth = n else min_depth = n;
            p.global(a);
            return .yes;
        }
        if (eq(a, &.{ "-depth", "-d" })) {
            depth_first = true;
            p.depth_given = true;
            p.global(a);
            return .yes;
        }
        if (eq(a, &.{ "-xdev", "-mount" })) {
            one_fs = true;
            p.global(a);
            return .yes;
        }
        if (eq(a, &.{"-follow"})) {
            follow = .always;
            return .yes;
        }
        if (eq(a, &.{"-daystart"})) {
            const t = zone.tm(p.start);
            const day = core.time.daysFromCivil(t.year, t.month, t.day);
            p.start = .{ .sec = zone.toUnix(day * 86400 + 86400) orelse p.start.sec, .nsec = 0 };
            return .yes;
        }
        if (eq(a, &.{"-size"})) {
            const v = p.arg(a);
            const unit: u64 = if (v.len == 0) 0 else switch (v[v.len - 1]) {
                'b', '0'...'9' => 512,
                'c' => 1,
                'w' => 2,
                'k' => 1024,
                'M' => 1 << 20,
                'G' => 1 << 30,
                else => 0,
            };
            if (unit == 0) core.die(1, "invalid -size type `{s}'", .{v[v.len -| 1..]});
            const d = if (std.ascii.isDigit(v[v.len - 1])) v else v[0 .. v.len - 1];
            return .{ .size = .{ .c = number(d) orelse core.die(1, "Invalid argument `{s}' to -size", .{v}), .unit = unit } };
        }
        if (eq(a, &.{"-empty"})) return .empty;
        if (eq(a, &.{"-perm"})) {
            const v = p.arg(a);
            const all = v.len > 0 and v[0] == '-';
            const any = v.len > 0 and v[0] == '/';
            const m = core.mode.Mode.parse(if (all or any) v[1..] else v) orelse core.die(1, "invalid mode {f}", .{core.q(v)});
            return .{ .perm = .{ .bits = m.apply(0, false, 0), .dir_bits = m.apply(0, true, 0), .how = if (all) .all else if (any) .any else .exact } };
        }
        if (eq(a, &.{ "-uid", "-gid", "-links", "-inum", "-used" })) {
            const v = p.arg(a);
            const n = number(v) orelse core.die(1, "non-numeric argument to {s}: {f}", .{ a, core.q(v) });
            return switch (a[1]) {
                'u' => if (a[2] == 'i') .{ .uid = n } else .{ .used = n },
                'g' => .{ .gid = n },
                'l' => .{ .links = n },
                else => .{ .inum = n },
            };
        }
        if (eq(a, &.{"-user"})) {
            const v = p.arg(a);
            return .{ .uid = .{ .cmp = .eq, .n = core.users.uidOf(v) orelse core.die(1, "invalid user name or UID argument to -user: {f}", .{core.q(v)}) } };
        }
        if (eq(a, &.{"-group"})) {
            const v = p.arg(a);
            return .{ .gid = .{ .cmp = .eq, .n = core.users.gidOf(v) orelse core.die(1, "invalid group name or GID argument to -group: {f}", .{core.q(v)}) } };
        }
        if (eq(a, &.{"-nouser"})) return .nouser;
        if (eq(a, &.{"-nogroup"})) return .nogroup;
        if (eq(a, &.{"-samefile"})) return .{ .same = p.reference(a) };
        if (eq(a, &.{"-newer"})) return .{ .newer = .{ .which = .mtime, .t = p.reference(a).mtime } };
        if (eq(a, &.{"-anewer"})) return .{ .newer = .{ .which = .atime, .t = p.reference(a).mtime } };
        if (eq(a, &.{"-cnewer"})) return .{ .newer = .{ .which = .ctime, .t = p.reference(a).mtime } };
        if (a.len == 8 and std.mem.startsWith(u8, a, "-newer")) {
            const which = letter(a[6]);
            if (which != null and a[7] == 't') {
                const v = p.arg(a);
                return .{ .newer = .{ .which = which.?, .t = core.date.parse(v, sys.now(.real), zone) orelse
                    core.die(1, "I cannot figure out how to interpret {f} as a date or time", .{core.q(v)}) } };
            }
            if (which != null) if (letter(a[7])) |y| return .{ .newer = .{ .which = which.?, .t = timeOf(p.reference(a), y) orelse
                core.die(1, "Cannot obtain birth time of file {f}", .{core.q(p.args[p.i - 1])}) } };
        }
        inline for (.{ .{ "-atime", Which.atime, 86400 }, .{ "-ctime", Which.ctime, 86400 }, .{ "-mtime", Which.mtime, 86400 }, .{ "-amin", Which.atime, 60 }, .{ "-cmin", Which.ctime, 60 }, .{ "-mmin", Which.mtime, 60 } }) |x| if (eq(a, &.{x[0]})) {
            const v = p.arg(a);
            return .{ .age = .{ .which = x[1], .c = number(v) orelse core.die(1, "invalid argument `{s}' to `{s}'", .{ v, a }), .unit = x[2], .origin = p.start } };
        };
        if (eq(a, &.{"-readable"})) return .{ .access = .{ .r = true } };
        if (eq(a, &.{"-writable"})) return .{ .access = .{ .w = true } };
        if (eq(a, &.{"-executable"})) return .{ .access = .{ .x = true } };
        if (eq(a, &.{"-fstype"})) return .{ .fstype = p.arg(a) };
        if (eq(a, &.{"-prune"})) {
            p.prunes = true;
            return .prune;
        }
        if (eq(a, &.{"-quit"})) {
            p.acts = true;
            return .quit;
        }
        const stdout: Stream = .{ .o = out, .name = "/dev/stdout" };
        if (eq(a, &.{ "-print", "-print0" })) {
            p.acts = true;
            return .{ .print = .{ .to = stdout, .end = if (a.len > 6) 0 else '\n' } };
        }
        if (eq(a, &.{ "-fprint", "-fprint0" })) {
            p.acts = true;
            return .{ .print = .{ .to = p.stream(p.arg(a)), .end = if (a.len > 7) 0 else '\n' } };
        }
        if (eq(a, &.{"-printf"})) {
            p.acts = true;
            return .{ .printf = .{ .to = stdout, .parts = format(p.arg(a)) } };
        }
        if (eq(a, &.{"-fprintf"})) {
            p.acts = true;
            const s = p.stream(p.arg(a));
            return .{ .printf = .{ .to = s, .parts = format(p.arg(a)) } };
        }
        if (eq(a, &.{"-ls"})) {
            p.acts = true;
            return .{ .ls = stdout };
        }
        if (eq(a, &.{"-fls"})) {
            p.acts = true;
            return .{ .ls = p.stream(p.arg(a)) };
        }
        if (eq(a, &.{"-exec"})) return p.command(a, false, false);
        if (eq(a, &.{"-ok"})) return p.command(a, false, true);
        if (eq(a, &.{"-execdir"})) return p.command(a, true, false);
        if (eq(a, &.{"-okdir"})) return p.command(a, true, true);
        if (eq(a, &.{"-delete"})) {
            p.acts = true;
            p.deletes = true;
            depth_first = true;
            return .delete;
        }
        core.die(1, "unknown predicate `{s}'", .{a});
    }
};

fn letter(c: u8) ?Which {
    return switch (c) {
        'a' => .atime,
        'B' => .btime,
        'c' => .ctime,
        'm' => .mtime,
        else => null,
    };
}

fn timeOf(s: sys.Stat, w: Which) ?sys.Time {
    return switch (w) {
        .atime => s.atime,
        .btime => s.btime,
        .ctime => s.ctime,
        .mtime => s.mtime,
    };
}

/// Split a -printf format into text and fields.
fn format(s: []const u8) []const Part {
    var r: std.ArrayListUnmanaged(Part) = .empty;
    var text: std.ArrayListUnmanaged(u8) = .empty;
    const flush = struct {
        fn f(l: *std.ArrayListUnmanaged(Part), t: *std.ArrayListUnmanaged(u8)) void {
            if (t.items.len > 0) l.append(core.arena, .{ .text = t.toOwnedSlice(core.arena) catch core.oom() }) catch core.oom();
        }
    }.f;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 1;
            const c = s[i];
            i += 1;
            if (c >= '0' and c <= '7') {
                var v: u32 = c - '0';
                var n: usize = 1;
                while (n < 3 and i < s.len and s[i] >= '0' and s[i] <= '7') : (n += 1) {
                    v = v * 8 + (s[i] - '0');
                    i += 1;
                }
                text.append(core.arena, @truncate(v)) catch core.oom();
                continue;
            }
            if (c == 'c') {
                flush(&r, &text);
                r.append(core.arena, .stop) catch core.oom();
                break;
            }
            const x: u8 = switch (c) {
                'a' => 7,
                'b' => 8,
                'f' => 12,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'v' => 11,
                '\\' => '\\',
                else => {
                    core.warn("warning: unrecognized escape `\\{c}'", .{c});
                    text.appendSlice(core.arena, &.{ '\\', c }) catch core.oom();
                    continue;
                },
            };
            text.append(core.arena, x) catch core.oom();
            continue;
        }
        if (s[i] != '%') {
            text.append(core.arena, s[i]) catch core.oom();
            i += 1;
            continue;
        }
        const b = i;
        i += 1;
        if (i < s.len and s[i] == '%') {
            text.append(core.arena, '%') catch core.oom();
            i += 1;
            continue;
        }
        const f0 = i;
        while (i < s.len and std.mem.indexOfScalar(u8, "-+ #0", s[i]) != null) i += 1;
        const flags = s[f0..i];
        const w0 = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        const width = std.fmt.parseInt(usize, s[w0..i], 10) catch 0;
        var precision: ?usize = null;
        if (i < s.len and s[i] == '.') {
            i += 1;
            const p0 = i;
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
            precision = std.fmt.parseInt(usize, s[p0..i], 10) catch 0;
        }
        if (i >= s.len) core.die(1, "error: {s} at end of format string", .{s[b..]});
        const c = s[i];
        i += 1;
        var sub: u8 = 0;
        if (std.mem.indexOfScalar(u8, "ABCT", c) != null and i < s.len) {
            sub = s[i];
            i += 1;
        }
        if (std.mem.indexOfScalar(u8, "abcdDfFgGhHiklmMnpPsStuUyYZABCT", c) == null) {
            core.warn("warning: unrecognized format directive `{s}'", .{s[b..i]});
            text.appendSlice(core.arena, s[b..i]) catch core.oom();
            continue;
        }
        flush(&r, &text);
        r.append(core.arena, .{ .field = .{ .c = c, .sub = sub, .flags = flags, .width = @min(width, 4096), .precision = precision } }) catch core.oom();
    }
    flush(&r, &text);
    return r.items;
}

// ── Evaluating ──────────────────────────────────────────────────────────────

fn eval(x: *const Expr, e: *Entry) bool {
    if (quitting) return false;
    switch (x.*) {
        .yes => return true,
        .no => return false,
        .not => |a| return !eval(a, e),
        .both => |a| return eval(a[0], e) and eval(a[1], e),
        .either => |a| return eval(a[0], e) or eval(a[1], e),
        .list => |a| {
            _ = eval(a[0], e);
            return eval(a[1], e);
        },
        .name => |a| return core.glob.match(a.pat, if (a.whole) e.path else e.base(), .{ .fold = a.fold, .utf8 = core.utf8 }),
        .lname => |a| {
            var b: [4096]u8 = undefined;
            if (kindOf(e) != .link) return false;
            const t = sys.readlinkAt(e.dir, e.name, &b) catch return false;
            return core.glob.match(a.pat, t, .{ .fold = a.fold, .utf8 = core.utf8 });
        },
        .regex => |r| return r.matchesAll(e.path),
        .kind => |a| {
            var k = kindOf(e);
            if (a.followed) {
                // The other way round from -type: through links unless -L is on.
                const top = follow == .always or (follow == .args and e.depth == 0);
                if (sys.statAt(e.dir, e.name, if (top) .nofollow else .follow)) |s| {
                    k = fromMode(s.mode);
                } else |err| if (err == error.ENOENT or err == error.ELOOP or err == error.ENOTDIR) {
                    k = .link;
                } else problem(err, e.path);
            }
            return a.mask >> @intFromEnum(k) & 1 != 0;
        },
        .empty => {
            if (kindOf(e) == .dir) {
                var d = sys.Dir.open(e.dir, e.name, if (follow == .never) .nofollow else .follow) catch |err| {
                    problem(err, e.path);
                    return false;
                };
                defer d.deinit();
                return (d.nextChild() catch return false) == null;
            }
            if (kindOf(e) != .file) return false;
            return (e.stat() orelse return false).size == 0;
        },
        .access => |a| {
            sys.access(e.dir, e.name, a) catch return false;
            return true;
        },
        .prune => {
            e.prune = true;
            return true;
        },
        .quit => {
            quitting = true;
            return true;
        },
        .print => |a| {
            a.to.o.write(e.path);
            a.to.o.byte(a.end);
            return true;
        },
        .exec => |a| return runExec(a, e),
        .delete => return remove(e),
        else => {},
    }
    const s = e.stat() orelse return false;
    switch (x.*) {
        .size => |a| return a.c.holds(std.math.divCeil(u64, s.size, a.unit) catch unreachable),
        .perm => |a| {
            const want = if (s.isDir()) a.dir_bits else a.bits;
            return switch (a.how) {
                .exact => s.perm() == want,
                .all => s.perm() & want == want,
                .any => want == 0 or s.perm() & want != 0,
            };
        },
        .uid => |a| return a.holds(s.uid),
        .gid => |a| return a.holds(s.gid),
        .nouser => return names.user(s.uid) == null,
        .nogroup => return names.groupName(s.gid) == null,
        .links => |a| return a.holds(s.nlink),
        .inum => |a| return a.holds(s.ino),
        .same => |a| return s.same(a),
        .newer => |a| return (timeOf(s, a.which) orelse return false).order(a.t) == .gt,
        .age => |a| {
            const t = timeOf(s, a.which).?;
            const d = @as(i128, a.origin.sec - t.sec) * 1000000000 + a.origin.nsec - t.nsec;
            const unit = @as(i128, a.unit) * 1000000000;
            // Days are whole days passed; minutes are rounded up.
            const n = if (a.unit == 60) -@divFloor(-d, unit) else @divFloor(d, unit);
            const want: i128 = a.c.n;
            return std.math.order(n, want) == a.c.cmp;
        },
        .used => |a| {
            const d = s.atime.sec - s.ctime.sec;
            return d >= 0 and a.holds(@intCast(@divFloor(d, 86400)));
        },
        .fstype => |a| return std.mem.eql(u8, a, fsType(s)),
        .printf => |a| {
            printf(a.to.o, a.parts, e, s);
            return true;
        },
        .ls => |a| {
            listing(a.o, e, s);
            return true;
        },
        else => unreachable,
    }
}

fn fromMode(m: u32) sys.Kind {
    return switch (m & S.IFMT) {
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

fn kindOf(e: *Entry) sys.Kind {
    if (e.kind == .unknown) if (e.stat()) |s| {
        e.kind = fromMode(s.mode);
    };
    return e.kind;
}

fn remove(e: *Entry) bool {
    if (std.mem.eql(u8, e.path, ".")) return true;
    const r = if (kindOf(e) == .dir) sys.rmdirAt(e.dir, e.name) else sys.unlinkAt(e.dir, e.name);
    r catch |err| {
        core.fail(err, "cannot delete {f}", .{core.qa(e.path)});
        status = 1;
        return false;
    };
    return true;
}

/// File system types by device, read once from /proc/self/mountinfo.
fn fsType(s: sys.Stat) []const u8 {
    const T = struct {
        var text: ?[]const u8 = null;
    };
    if (T.text == null) T.text = core.input.readFile("/proc/self/mountinfo") catch "";
    var b: [32]u8 = undefined;
    const id = std.fmt.bufPrint(&b, "{d}:{d}", .{ s.dev_major, s.dev_minor }) catch unreachable;
    var it = std.mem.splitScalar(u8, T.text.?, '\n');
    var r: []const u8 = "unknown";
    while (it.next()) |l| {
        var f = std.mem.tokenizeScalar(u8, l, ' ');
        _ = f.next();
        _ = f.next();
        if (!std.mem.eql(u8, f.next() orelse continue, id)) continue;
        while (f.next()) |x| if (std.mem.eql(u8, x, "-")) {
            r = f.next() orelse r;
            break;
        };
    }
    return r;
}

fn field(o: *core.Out, f: @FieldType(Part, "field"), text: []const u8) void {
    const t = text[0..@min(text.len, f.precision orelse text.len)];
    if (std.mem.indexOfScalar(u8, f.flags, '-') != null) o.left(t, f.width) else {
        // Most fields are formatted as text, where a zero flag means nothing.
        const zero = std.mem.indexOfScalar(u8, f.flags, '0') != null and (f.c == 'm' or f.c == 'd');
        if (zero and t.len < f.width) {
            o.splat('0', f.width - t.len);
            o.write(t);
        } else o.right(t, f.width);
    }
}

/// The last component with any slash that ends it.
fn lastPart(p: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, p, "/");
    if (t.len == 0) return "/";
    return p[if (std.mem.lastIndexOfScalar(u8, t, '/')) |k| k + 1 else 0..];
}

fn dirName(p: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, p, "/");
    const k = std.mem.lastIndexOfScalar(u8, t, '/') orelse return if (t.len == 0) "" else ".";
    return t[0..k];
}

fn printf(o: *core.Out, parts: []const Part, e: *Entry, s: sys.Stat) void {
    for (parts) |x| switch (x) {
        .text => |t| o.write(t),
        .stop => return o.flush(),
        .field => |f| {
            var b: [4096]u8 = undefined;
            const n = struct {
                fn dec(z: []u8, v: anytype) []const u8 {
                    return std.fmt.bufPrint(z, "{d}", .{v}) catch unreachable;
                }
            }.dec;
            field(o, f, switch (f.c) {
                'p' => e.path,
                'f' => lastPart(e.path),
                'h' => dirName(e.path),
                'P' => std.mem.trimStart(u8, e.path[e.root_len..], "/"),
                'H' => e.path[0..e.root_len],
                's' => n(&b, s.size),
                'b' => n(&b, s.blocks),
                'k' => n(&b, (s.blocks + 1) / 2),
                'd' => n(&b, e.depth),
                'D' => n(&b, @as(u64, s.dev_major) << 8 | (s.dev_minor & 0xff) | (@as(u64, s.dev_minor & 0xfff00) << 12)),
                'i' => n(&b, s.ino),
                'n' => n(&b, s.nlink),
                'm' => std.fmt.bufPrint(&b, "{s}{o}", .{ if (std.mem.indexOfScalar(u8, f.flags, '#') != null) "0" else "", s.perm() }) catch unreachable,
                'M' => blk: {
                    b[0] = core.mode.letter(s.mode);
                    b[1..10].* = core.mode.text(s.mode);
                    break :blk b[0..10];
                },
                'u' => names.user(s.uid) orelse n(&b, s.uid),
                'g' => names.groupName(s.gid) orelse n(&b, s.gid),
                'U' => n(&b, s.uid),
                'G' => n(&b, s.gid),
                'l' => if (s.isLink()) sys.readlinkAt(e.dir, e.name, &b) catch "" else "",
                'y' => typeLetter(&b, s.mode),
                'Y' => if (!s.isLink()) typeLetter(&b, s.mode) else if (sys.statAt(e.dir, e.name, .follow)) |t| typeLetter(&b, t.mode) else |err| if (err == error.ELOOP) "L" else "N",
                'F' => fsType(s),
                'S' => if (s.size == 0) "1" else shortest(&b, @as(f64, @floatFromInt(s.blocks)) * 512 / @as(f64, @floatFromInt(s.size))),
                'a', 'c', 't' => when(&b, if (f.c == 'a') s.atime else if (f.c == 'c') s.ctime else s.mtime, 0),
                'A' => when(&b, s.atime, f.sub),
                'B' => if (s.btime) |t| when(&b, t, f.sub) else "",
                'C' => when(&b, s.ctime, f.sub),
                'T' => when(&b, s.mtime, f.sub),
                else => "",
            });
        },
    };
}

fn shortest(b: []u8, v: f64) []const u8 {
    // As %g prints: six significant digits without trailing zeros.
    const digits: usize = if (v >= 100) 3 else if (v >= 10) 4 else if (v >= 1) 5 else 6;
    const s = std.fmt.bufPrint(b, "{d:.[1]}", .{ v, digits }) catch return "?";
    return std.mem.trimEnd(u8, std.mem.trimEnd(u8, s, "0"), ".");
}

fn typeLetter(b: []u8, m: u32) []const u8 {
    b[0] = core.mode.letter(m);
    if (b[0] == '-') b[0] = 'f';
    return b[0..1];
}

/// A time as %t and %Tk print it, with the fraction in ten digits.
fn when(b: []u8, t: sys.Time, sub: u8) []const u8 {
    var q: core.quote.Buf = .{};
    const tm = zone.tm(t);
    switch (sub) {
        0 => {
            core.time.strftime(&q, "%a %b %e %H:%M:%S.%N", tm);
            q.write("0 ");
            core.time.strftime(&q, "%Y", tm);
        },
        '@' => {
            core.time.strftime(&q, "%s.%N", tm);
            q.byte('0');
        },
        '+' => {
            core.time.strftime(&q, "%Y-%m-%d+%H:%M:%S.%N", tm);
            q.byte('0');
        },
        'S', 'T' => {
            core.time.strftime(&q, if (sub == 'S') "%S.%N" else "%H:%M:%S.%N", tm);
            q.byte('0');
        },
        else => core.time.strftime(&q, &.{ '%', sub }, tm),
    }
    @memcpy(b[0..q.len], q.text());
    return b[0..q.len];
}

/// One line as `ls -dils` prints it.
fn listing(o: *core.Out, e: *Entry, s: sys.Stat) void {
    var b: [4096]u8 = undefined;
    o.print("{d: >9} {d: >6} {c}{s} {d: >3} ", .{ s.ino, (s.blocks + 1) / 2, core.mode.letter(s.mode), core.mode.text(s.mode), s.nlink });
    o.left(names.user(s.uid) orelse std.fmt.bufPrint(&b, "{d}", .{s.uid}) catch unreachable, 8);
    o.byte(' ');
    o.left(names.groupName(s.gid) orelse std.fmt.bufPrint(&b, "{d}", .{s.gid}) catch unreachable, 8);
    o.byte(' ');
    if (s.isDevice()) o.print("{d: >3}, {d: >3}", .{ s.rdev_major, s.rdev_minor }) else o.print("{d: >8}", .{s.size});
    o.byte(' ');
    const now = sys.now(.real);
    const recent = s.mtime.sec <= now.sec and s.mtime.sec > now.sec - 31556952 / 2;
    core.time.strftime(o, if (recent) "%b %e %H:%M" else "%b %e  %Y", zone.tm(s.mtime));
    o.byte(' ');
    core.quote.put(o, e.path, .escape, .{ .utf8 = core.utf8 });
    if (s.isLink()) if (sys.readlinkAt(e.dir, e.name, &b)) |t| {
        o.write(" -> ");
        core.quote.put(o, t, .escape, .{ .utf8 = core.utf8 });
    } else |_| {};
    o.byte('\n');
}

// ── Running commands ────────────────────────────────────────────────────────

/// Total size of the arguments given to one "+" command.
const max_args = 128 * 1024;

fn runExec(x: *Exec, e: *Entry) bool {
    const shown = if (x.in_dir) std.mem.concat(core.arena, u8, &.{ "./", e.base() }) catch core.oom() else e.path;
    if (x.batch) {
        const p = core.dupe(shown);
        x.pending.append(core.arena, p) catch core.oom();
        x.bytes += p.len + 9;
        // With -execdir only files of one directory may share a command.
        if (x.bytes >= max_args or x.in_dir) flushBatch(x, e.dir);
        return true;
    }
    const argv = core.alloc([]const u8, x.argv.len);
    for (x.argv, argv) |a, *w| w.* = std.mem.replaceOwned(u8, core.arena, a, "{}", shown) catch core.oom();
    if (x.ask) {
        out.flush();
        const er = core.errOut();
        er.write("< ");
        er.write(argv[0]);
        er.print(" ... {s} > ? ", .{e.path});
        er.flush();
        if (!answer()) return false;
    }
    return start(argv, if (x.in_dir) e.dir else null);
}

fn answer() bool {
    var first: u8 = 0;
    var n: usize = 0;
    while (true) : (n += 1) {
        var c: [1]u8 = undefined;
        if ((sys.read(0, &c) catch 0) == 0 or c[0] == '\n') break;
        if (n == 0) first = c[0];
    }
    return first == 'y' or first == 'Y';
}

fn start(argv: []const []const u8, dir: ?sys.fd_t) bool {
    out.flush();
    for (streams.items) |s| s.o.flush();
    const pid = sys.fork() catch |e| core.dieErr(1, e, "cannot fork", .{});
    if (pid == 0) {
        if (dir) |d| if (d != sys.cwd) sys.fchdir(d) catch |e| {
            core.fail(e, "failed to change directory", .{});
            sys.exit(1);
        };
        const e = core.proc.exec(argv, core.environ);
        core.fail(e, "{f}", .{core.qa(argv[0])});
        sys.exit(core.proc.execStatus(e));
    }
    const w = (sys.wait(pid, .{}, false) catch return false) orelse return false;
    return switch (w.exit) {
        .exited => |s| s == 0,
        else => false,
    };
}

fn flushBatch(x: *Exec, dir: ?sys.fd_t) void {
    if (x.pending.items.len == 0) return;
    const argv = std.mem.concat(core.arena, []const u8, &.{ x.argv, x.pending.items }) catch core.oom();
    if (!start(argv, if (x.in_dir) dir else null)) status = 1;
    x.pending.clearRetainingCapacity();
    x.bytes = 0;
}

// ── Walking ─────────────────────────────────────────────────────────────────

/// Directory handles kept open; deeper down, outer ones are closed and reopened.
const max_open = 64;

const Level = struct { fd: sys.fd_t, st: ?sys.Stat, up: ?*Level, depth: usize };

var expr: *Expr = undefined;
var path: std.ArrayListUnmanaged(u8) = .empty;
var root_dev: u64 = 0;

fn visit(e: *Entry) void {
    if (e.depth >= min_depth) _ = eval(expr, e);
}

fn walk(e: *Entry, up: ?*Level) void {
    const is_dir = kindOf(e) == .dir;
    if (e.failed) return;
    if (is_dir and follow != .never) if (e.stat()) |s| {
        // Following links can lead back to a directory being searched.
        var l = up;
        while (l) |x| : (l = x.up) if (x.st) |t| if (t.same(s)) {
            core.warn("File system loop detected; {f} is part of the same file system loop as {f}.", .{ core.qa(e.path), core.qa(e.path[0..outer(e.path, e.depth - x.depth)]) });
            status = 1;
            return;
        };
    };
    if (!depth_first) visit(e);
    if (is_dir and !quitting and e.depth < max_depth and (!e.prune or depth_first)) descend(e, up);
    if (depth_first and !quitting) visit(e);
}

/// Length of `p` without its last `n` components.
fn outer(p: []const u8, n: usize) usize {
    var end = p.len;
    for (0..n) |_| end = std.mem.lastIndexOfScalar(u8, p[0..end], '/') orelse end;
    return end;
}

fn descend(e: *Entry, up: ?*Level) void {
    if (one_fs and e.depth > 0) if (e.stat()) |s| if (s.dev() != root_dev) return;
    const through = follow == .always or (follow == .args and e.depth == 0);
    var d = sys.Dir.open(e.dir, e.name, if (through) .follow else .nofollow) catch |x| {
        problem(x, e.path);
        return;
    };
    var here: Level = .{ .fd = d.fd, .st = null, .up = up, .depth = e.depth };
    if (follow != .never or e.depth >= max_open) here.st = sys.fstat(d.fd) catch null;
    // Names are read before any is visited: commands may change the directory.
    var mem: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer mem.deinit();
    const a = mem.allocator();
    const Name = struct { s: []const u8, kind: sys.Kind };
    var list: std.ArrayListUnmanaged(Name) = .empty;
    while (d.nextChild() catch |x| blk: {
        problem(x, e.path);
        break :blk null;
    }) |n| list.append(a, .{ .s = a.dupe(u8, n.name) catch core.oom(), .kind = n.kind }) catch core.oom();

    var far = up;
    for (1..max_open) |_| far = if (far) |x| x.up else null;
    if (far) |x| if (x.fd >= 0) {
        if (x.st == null) x.st = sys.fstat(x.fd) catch null;
        sys.close(x.fd);
        x.fd = -1;
    };

    const len = path.items.len;
    const root_len = e.root_len;
    if (path.items[len - 1] != '/') path.append(core.arena, '/') catch core.oom();
    const dir_len = path.items.len;
    for (list.items) |n| {
        path.items.len = dir_len;
        path.appendSlice(core.arena, n.s) catch core.oom();
        var c: Entry = .{ .path = path.items, .root_len = root_len, .dir = here.fd, .name = n.s, .kind = n.kind, .depth = e.depth + 1 };
        if (follow == .always and n.kind == .link) c.kind = .unknown;
        walk(&c, &here);
        if (quitting) break;
    }
    path.items.len = len;
    e.path = path.items;
    if (up) |x| if (x.fd < 0) {
        // Come back up through "..", and only to the directory we left.
        const fd = sys.openAt(here.fd, "..", .{ .directory = true }) catch -1;
        const same = fd >= 0 and x.st != null and if (sys.fstat(fd)) |s| s.same(x.st.?) else |_| false;
        if (!same) {
            core.die(1, "{f}: directory changed while it was being searched", .{core.qa(e.path)});
        }
        x.fd = fd;
        e.dir = fd;
    };
    sys.close(here.fd);
}

fn search(root: []const u8) void {
    path.clearRetainingCapacity();
    path.appendSlice(core.arena, root) catch core.oom();
    var e: Entry = .{ .path = path.items, .root_len = root.len, .dir = sys.cwd, .name = root, .kind = .unknown, .depth = 0 };
    const s = look(sys.cwd, root, true) catch |x| return problem(x, root);
    e.st = s;
    e.kind = fromMode(s.mode);
    root_dev = s.dev();
    walk(&e, null);
}

fn run(args: []const []const u8) u8 {
    zone = .local();
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-H")) {
            follow = .args;
        } else if (std.mem.eql(u8, a, "-L")) {
            follow = .always;
        } else if (std.mem.eql(u8, a, "-P")) {
            follow = .never;
        } else if (std.mem.eql(u8, a, "-D")) {
            i += 1;
        } else if (std.mem.startsWith(u8, a, "-O")) {} else if (std.mem.eql(u8, a, "--")) {
            i += 1;
            break;
        } else break;
    }
    const first = @min(i, args.len);
    i = first;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (a.len > 0 and (a[0] == '-' and a.len > 1 or std.mem.eql(u8, a, "(") or std.mem.eql(u8, a, "!") or std.mem.eql(u8, a, ")"))) break;
    }
    const roots: []const []const u8 = if (i > first) args[first..i] else &.{"."};
    var p: Parser = .{ .args = args[i..], .start = sys.now(.real) };
    if (p.args.len > 0) {
        expr = p.list();
        if (p.is(&.{")"})) core.die(1, "you have too many ')'", .{});
    } else expr = p.make(.yes);
    if (p.deletes and p.prunes and !p.depth_given)
        core.die(1, "The -delete action automatically turns on -depth, but -prune does nothing when -depth is in effect.  If you want to carry on anyway, just explicitly use the -depth option.", .{});
    if (!p.acts) expr = p.make(.{ .both = .{ expr, p.make(.{ .print = .{ .to = .{ .o = out, .name = "" }, .end = '\n' } }) } });

    for (roots) |r| {
        if (quitting or out.failed()) break;
        search(r);
    }
    for (execs.items) |x| flushBatch(x, null);
    for (streams.items) |s| {
        s.o.flush();
        if (s.o.err) |e| core.dieErr(1, e, "failed to write output to {f}", .{core.qa(s.name)});
    }
    return status;
}
