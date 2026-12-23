//! ztail - print the last part of files, and what is added to them, as GNU tail does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const text = core.text;

pub const std_options = core.std_options;

const help =
    \\Usage: ztail [OPTION]... [FILE]...
    \\Print the last 10 lines of each FILE to standard output.
    \\With more than one FILE, precede each with a header giving the file name.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\  -c, --bytes=[+]NUM       output the last NUM bytes; or use -c +NUM to output
    \\                             starting with byte NUM of each file
    \\  -f, --follow[={name|descriptor}]  output appended data as the file grows;
    \\                             an absent argument means 'descriptor'
    \\  -F                       same as --follow=name --retry
    \\  -n, --lines=[+]NUM       output the last NUM lines, instead of the last 10;
    \\                             or use -n +NUM to skip NUM-1 lines at the start
    \\      --max-unchanged-stats=N  with --follow=name, look for a new FILE of the
    \\                             name after N (default 5) rounds without change
    \\      --pid=PID            with -f, terminate after process PID dies; can be
    \\                             repeated to watch several processes
    \\  -q, --quiet, --silent    never output headers giving file names
    \\      --retry              keep trying to open a file if it is inaccessible
    \\  -s, --sleep-interval=N   with -f, look for changes every N seconds (0.1)
    \\  -v, --verbose            always output headers giving file names
    \\  -z, --zero-terminated    lines end with NUL, not newline
    \\      --help               display this help and exit
    \\      --version            output version information and exit
    \\
    \\NUM may have a multiplier suffix: b 512, kB 1000, K 1024, MB 1000*1000,
    \\M 1024*1024, and so on for G, T, P, E, Z, Y, R, Q. KiB=K, MiB=M, and so on.
    \\
    \\With --follow (-f), tail follows the file itself, even if it is renamed. Use
    \\--follow=name to follow whatever file has the name, as when logs are rotated.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "ztail", help, run);
}

const O = enum { bytes, follow, F, lines, unchanged, pid, quiet, retry, interval, verbose, zero, digit, ignored, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .bytes, .s = 'c', .l = "bytes", .arg = .required },
    .{ .id = .follow, .s = 'f' },
    .{ .id = .follow, .l = "follow", .arg = .optional },
    .{ .id = .F, .s = 'F' },
    .{ .id = .lines, .s = 'n', .l = "lines", .arg = .required },
    .{ .id = .unchanged, .l = "max-unchanged-stats", .arg = .required },
    .{ .id = .ignored, .l = "-disable-inotify" },
    .{ .id = .pid, .l = "pid", .arg = .required },
    .{ .id = .quiet, .s = 'q', .l = "quiet" },
    .{ .id = .quiet, .l = "silent" },
    .{ .id = .retry, .l = "retry" },
    .{ .id = .interval, .s = 's', .l = "sleep-interval", .arg = .required },
    .{ .id = .verbose, .s = 'v', .l = "verbose" },
    .{ .id = .zero, .s = 'z', .l = "zero-terminated" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
} ++ digits: {
    var d: [10]P.Opt = undefined;
    for (&d, "0123456789") |*o, c| o.* = .{ .id = .digit, .s = c };
    break :digits d;
};

const What = struct {
    in_bytes: bool = false,
    n: u64 = 10,
    /// `n` counts from the start: print what comes after that many.
    from_start: bool = false,

    fn set(w: *What, v: []const u8, in_bytes: bool) void {
        w.in_bytes = in_bytes;
        w.from_start = v.len > 0 and v[0] == '+';
        const s = if (v.len > 0 and v[0] == '-') v[1..] else v;
        w.n = if (in_bytes) text.amount(s, "bytes") else text.amount(s, "lines");
    }
};

var what: What = .{};
var delim: u8 = '\n';
var follow = false;
var by_name = false;
var retry = false;
var headers = false;
var several = false;
var buf: [131072]u8 = undefined;

fn run(all: []const []const u8) u8 {
    var args = all;
    if (oldForm(args)) args = args[1..];
    var quiet = false;
    var verbose = false;
    var unchanged: u64 = 5;
    var interval: sys.Time = .{ .sec = 0, .nsec = 100000000 };
    var pids: std.ArrayListUnmanaged(sys.pid_t) = .empty;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .bytes => what.set(o.value.?, true),
        .lines => what.set(o.value.?, false),
        .follow => {
            follow = true;
            by_name = if (o.value) |v| core.opts.choice(bool, "--follow", v, &.{ .{ "descriptor", false }, .{ "name", true } }, 1) else false;
        },
        .F => {
            follow = true;
            by_name = true;
            retry = true;
        },
        .retry => retry = true,
        .unchanged => unchanged = switch (text.number(o.value.?)) {
            .value => |n| n,
            .huge => std.math.maxInt(u64),
            .invalid => core.die(1, "invalid maximum number of unchanged stats between opens: {f}", .{core.q(o.value.?)}),
        },
        .pid => {
            const n = text.number(o.value.?);
            if (n == .invalid) core.die(1, "invalid PID: {f}", .{core.q(o.value.?)});
            const pid = if (n == .value) std.math.cast(sys.pid_t, n.value) else null;
            pids.append(core.arena, pid orelse core.dieErr(1, error.EOVERFLOW, "invalid PID: {f}", .{core.q(o.value.?)})) catch core.oom();
        },
        .interval => {
            const v = text.float.parse(o.value.?);
            if (v.len == 0 or v.len != o.value.?.len or !(v.value >= 0)) core.die(1, "invalid number of seconds: {f}", .{core.q(o.value.?)});
            const s = @min(v.value, 1e9);
            interval = .{ .sec = @intFromFloat(s), .nsec = @intFromFloat((s - @floor(s)) * 1e9) };
        },
        .quiet => {
            quiet = true;
            verbose = false;
        },
        .verbose => {
            verbose = true;
            quiet = false;
        },
        .zero => delim = 0,
        .ignored => {},
        .digit => {
            const a = args[p.i - 1];
            core.die(1, "option used in invalid context -- {c}", .{a[a.len - p.cluster.len - 1]});
        },
        .help => core.help(),
        .version => core.version(),
    };
    if (retry) {
        if (!follow) {
            core.warn("warning: --retry ignored; --retry is useful only when following", .{});
            retry = false;
        } else if (!by_name) core.warn("warning: --retry only effective for the initial open", .{});
    }
    if (pids.items.len > 0 and !follow) core.warn("warning: PID ignored; --pid=PID is useful only when following", .{});
    // "+N" starts with item N, so it passes over one less.
    if (what.from_start and what.n > 0) what.n -= 1;

    const names = text.files(p.operands.items);
    if (by_name) for (names) |n| if (std.mem.eql(u8, n, "-")) core.die(1, "cannot follow {f} by name", .{core.q("-")});
    if (what.n == 0 and !what.from_start and !follow) return 0;
    several = names.len > 1;
    headers = verbose or (several and !quiet);

    const files = core.alloc(File, names.len);
    var ok = true;
    for (files, names) |*f, n| {
        f.* = .{ .name = n };
        ok = f.start() and ok;
        if (core.out.failed()) break;
    }
    text.checkOut();
    if (follow and !core.out.failed()) ok = followAll(files, interval, unchanged, pids.items) and ok;
    text.checkOut();
    return @intFromBool(!ok);
}

/// "-5", "+5", "-5cf": a count, a letter for the unit and maybe an f, as the first
/// argument and with at most one file after it.
fn oldForm(args: []const []const u8) bool {
    if (args.len == 0 or args[0].len == 0) return false;
    if (args.len > 1) {
        const second = args[1];
        const file = args.len == 2 and !(second.len > 1 and second[0] == '-');
        if (!file and !(args.len <= 3 and std.mem.eql(u8, second, "--"))) return false;
    }
    const a = args[0];
    if (a[0] != '+' and a[0] != '-') return false;
    // A lone "-" is a name, and "-c" an option that wants a value.
    if (a[0] == '-' and (a.len == 1 or (a.len == 2 and a[1] == 'c'))) return false;
    if (a[0] == '+') if (core.getenv("_POSIX2_VERSION")) |v| {
        const n = std.fmt.parseInt(i64, v, 10) catch 200809;
        if (n >= 200112 and n < 200809) return false;
    };
    const letters = std.mem.trimStart(u8, a[1..], "0123456789");
    const digits = a[1 .. a.len - letters.len];
    var times: u64 = 1;
    var in_bytes = false;
    var rest = letters;
    if (rest.len > 0) switch (rest[0]) {
        'b', 'c', 'l' => {
            if (rest[0] == 'b') times = 512;
            in_bytes = rest[0] != 'l';
            rest = rest[1..];
        },
        else => {},
    };
    const grows = std.mem.eql(u8, rest, "f");
    if (rest.len > 0 and !grows) return false;
    const n = if (digits.len == 0) 10 else switch (text.number(digits)) {
        .value => |v| v,
        else => core.dieErr(1, error.ERANGE, "invalid number: {f}", .{core.q(a)}),
    };
    what = .{ .in_bytes = in_bytes, .n = n *| times, .from_start = a[0] == '+' };
    follow = grows;
    return true;
}

// ── The last part of a file ─────────────────────────────────────────────────

var any_header = false;
/// The file whose contents were printed last.
var shown: ?*const File = null;

const File = struct {
    name: []const u8,
    fd: ?sys.fd_t = null,
    /// What was seen when the file was last looked at.
    st: sys.Stat = undefined,
    /// How far the file has been read.
    at: u64 = 0,
    /// Why it could not be opened; null when it could, or never was looked for.
    failure: ?sys.Error = null,
    /// It is of a kind that cannot be followed.
    unfit: bool = false,
    /// It has been given up.
    ignore: bool = false,
    /// Rounds without a change.
    still: u64 = 0,

    fn isStdin(f: *const File) bool {
        return std.mem.eql(u8, f.name, "-");
    }

    fn title(f: *const File) []const u8 {
        return if (f.isStdin()) "standard input" else f.name;
    }

    fn header(f: *const File) void {
        shown = f;
        if (!headers) return;
        core.out.write(if (any_header) "\n==> " else "==> ");
        core.out.write(f.title());
        core.out.write(" <==\n");
        any_header = true;
    }

    /// Print the part asked for, and keep the file open if it is to be followed.
    fn start(f: *File) bool {
        // A pipe may have no writer yet, or one that says nothing for long. Among
        // several files it must not hold up the others.
        const fd = if (f.isStdin()) 0 else sys.open(f.name, .{ .nonblock = follow and several }) catch |e| {
            core.fail(e, "cannot open {f} for reading", .{core.qa(f.name)});
            f.failure = e;
            f.ignore = !retry;
            return false;
        };
        f.header();
        var ok = true;
        f.print(fd) catch |e| if (e != error.EAGAIN) {
            core.fail(e, "error reading {f}", .{core.qa(f.title())});
            ok = false;
        };
        if (!follow) {
            if (!f.isStdin()) sys.close(fd);
            return ok;
        }
        f.st = sys.fstat(fd) catch |e| {
            core.fail(e, "error reading {f}", .{core.qa(f.title())});
            f.ignore = !retry;
            return false;
        };
        if (!fit(f.st)) {
            core.warn("{f}: cannot follow end of this type of file{s}", .{ core.qf(f.title()), if (retry) "" else "; giving up on this name" });
            f.unfit = true;
            ok = false;
        }
        if (!ok) {
            f.ignore = !retry;
            f.failure = error.EISDIR;
            if (!f.isStdin()) sys.close(fd);
            return false;
        }
        f.fd = fd;
        return true;
    }

    fn print(f: *File, fd: sys.fd_t) sys.Error!void {
        const st = try sys.fstat(fd);
        // Small sizes may be those of files the kernel makes up while they are read.
        const sized = st.isReg() and st.size > 4096;
        var at: ?u64 = if (st.isReg()) sys.seek(fd, 0, .cur) catch null else null;
        if (what.from_start) {
            if (what.in_bytes) {
                if (at != null and sized) {
                    f.at = try sys.seek(fd, std.math.cast(i64, @min(at.? +| what.n, std.math.maxInt(i64))) orelse unreachable, .set);
                } else f.at = (at orelse 0) + try passBytes(fd, what.n);
            } else f.at = (at orelse 0) + try passLines(fd, what.n);
            f.at += try copy(fd);
            return;
        }
        if (sized and at != null) {
            const end: u64 = @intCast(st.size);
            if (at.? < end) at = if (what.in_bytes) @max(at.?, end -| what.n) else try lastLines(fd, at.?, end);
            _ = try sys.seek(fd, @intCast(at.?), .set);
            f.at = at.? + try copy(fd);
            return;
        }
        f.at = (at orelse 0) + try keepLast(fd);
    }
};

/// Whether files of this kind can grow.
fn fit(st: sys.Stat) bool {
    return switch (st.kind()) {
        sys.S.IFREG, sys.S.IFIFO, sys.S.IFSOCK, sys.S.IFCHR => true,
        else => false,
    };
}

/// Print everything up to the end and return how much it was.
fn copy(fd: sys.fd_t) sys.Error!u64 {
    var n: u64 = 0;
    while (true) {
        const got = try text.read(fd, &buf);
        if (got == 0) return n;
        core.out.write(buf[0..got]);
        n += got;
    }
}

fn passBytes(fd: sys.fd_t, count: u64) sys.Error!u64 {
    var n: u64 = 0;
    while (n < count) {
        const got = try sys.read(fd, buf[0..@min(count - n, buf.len)]);
        if (got == 0) break;
        n += got;
    }
    return n;
}

/// Pass over lines, and print what was read after them.
fn passLines(fd: sys.fd_t, count: u64) sys.Error!u64 {
    var n: u64 = 0;
    var left = count;
    while (left > 0) {
        const got = try sys.read(fd, &buf);
        if (got == 0) break;
        n += got;
        const k = text.count(buf[0..got], delim);
        if (k >= left) {
            core.out.write(buf[text.afterNth(buf[0..got], delim, @intCast(left))..got]);
            break;
        }
        left -= k;
    }
    return n;
}

/// Where the last lines of a file begin, found by reading it from its end.
fn lastLines(fd: sys.fd_t, start: u64, end: u64) sys.Error!u64 {
    if (what.n == 0) return end;
    var left = what.n;
    var at = end;
    while (at > start) {
        const n: usize = @intCast(@min(at - start, 65536));
        at -= n;
        _ = try sys.seek(fd, @intCast(at), .set);
        const b = buf[0..try sys.readFull(fd, buf[0..n])];
        // The file got shorter; what is left of it is printed.
        if (b.len < n) return start;
        // The end of the last line does not begin another one.
        const last = at + n == end and b[n - 1] == delim;
        const in = b[0 .. n - @intFromBool(last)];
        const k = text.count(in, delim);
        if (k >= left) return at + text.afterNth(in, delim, @intCast(k - left + 1));
        left -= k;
    }
    return start;
}

/// Read to the end while keeping only what may be wanted, then print that.
fn keepLast(fd: sys.fd_t) sys.Error!u64 {
    var t: text.Tail = .{};
    var total: u64 = 0;
    while (true) {
        const before = t.bytes;
        // A pipe with nothing more in it for now has shown what there is.
        const more = t.fill(fd, if (what.in_bytes) null else delim) catch |e| if (e == error.EAGAIN) false else return e;
        if (!more) break;
        total += t.bytes - before;
        while (t.first != t.last) {
            const b = t.first.?;
            // One line more is kept, because the last one may turn out not to end.
            if (if (what.in_bytes) t.bytes - b.n < what.n else t.ends - b.ends <= what.n) break;
            t.drop();
        }
    }
    var skip = if (what.in_bytes) t.bytes -| what.n else (t.ends + @intFromBool(t.unended(delim))) -| what.n;
    var p = t.first;
    while (p) |b| : (p = b.next) {
        var from: usize = 0;
        if (skip > 0) {
            const has: u64 = if (what.in_bytes) b.n else b.ends;
            if (has < skip or (has == skip and what.in_bytes)) {
                skip -= has;
                continue;
            }
            from = if (what.in_bytes) @intCast(skip) else text.afterNth(b.data[0..b.n], delim, @intCast(skip));
            skip = 0;
        }
        core.out.write(b.data[from..b.n]);
    }
    return total;
}

// ── Following ───────────────────────────────────────────────────────────────

/// Follow until the watched processes end. False when no file was left to follow.
fn followAll(files: []File, interval: sys.Time, unchanged: u64, pids: []const sys.pid_t) bool {
    // A pipe on standard input ends when its writer does, so there is nothing to wait
    // for.
    var left = files.len;
    for (files) |*f| if (f.fd != null and f.isStdin() and f.st.kind() == sys.S.IFIFO) {
        f.ignore = true;
        f.fd = null;
        left -= 1;
    };
    if (left == 0) return true;
    // Only a pipe can lose its reader.
    const watch_output = if (sys.fstat(1)) |st| st.kind() == sys.S.IFIFO or st.kind() == sys.S.IFSOCK else |_| false;
    var last_round = false;
    while (true) {
        var any = false;
        for (files) |*f| {
            if (f.ignore) continue;
            if (f.fd == null) {
                look(f);
                if (f.fd == null) continue;
            }
            any = check(f, unchanged) or any;
            if (core.out.failed()) return true;
        }
        core.out.flush();
        if (core.out.failed()) return true;
        // With --retry a name that is missing may still come.
        for (files) |f| {
            if (!f.ignore and (f.fd != null or retry)) break;
        } else {
            core.warn("no files remaining", .{});
            return false;
        }
        if (any) continue;
        // After the watched processes have ended, look once more for their last words.
        if (last_round) return true;
        last_round = pids.len > 0 and for (pids) |pid| {
            if (alive(pid)) break false;
        } else true;
        if (last_round) continue;
        if (!pause(interval, watch_output)) {
            // End as a write to the pipe would have ended it.
            sys.onSignal(sigpipe, .default) catch {};
            sys.kill(sys.getpid(), sigpipe) catch {};
            sys.exit(1);
        }
    }
}

const sigpipe = core.proc.sig("PIPE");

/// Wait for a round. False when nobody reads the output any more.
fn pause(interval: sys.Time, watch_output: bool) bool {
    if (!watch_output) {
        var t = interval;
        while (!sys.sleep(&t)) {}
        return true;
    }
    const ms = @as(i128, interval.sec) * 1000 + interval.nsec / 1000000;
    var p = [_]sys.Poll{.{ .fd = 1, .want = .{ .band = true } }};
    _ = sys.poll(&p, @intCast(@min(ms, std.math.maxInt(i32)))) catch 0;
    return !(p[0].got.err or p[0].got.hup);
}

fn alive(pid: sys.pid_t) bool {
    sys.kill(pid, 0) catch |e| return e == error.EPERM;
    return true;
}

/// Print what was added to a file. Says whether there was anything.
fn check(f: *File, unchanged: u64) bool {
    const st = sys.fstat(f.fd.?) catch |e| {
        core.fail(e, "{f}", .{core.qf(f.title())});
        f.failure = e;
        sys.close(f.fd.?);
        f.fd = null;
        return false;
    };
    const same = st.isReg() and st.size == f.st.size and st.mtime.order(f.st.mtime) == .eq and st.size == f.at;
    if (same) {
        f.still += 1;
        if (by_name and f.still > unchanged) {
            f.still = 0;
            look(f);
        }
        return false;
    }
    f.still = 0;
    if (st.isReg() and st.size < f.at) {
        core.warn("{f}: file truncated", .{core.qf(f.title())});
        _ = sys.seek(f.fd.?, 0, .set) catch 0;
        f.at = 0;
    }
    f.st = st;
    var any = false;
    while (true) {
        // A pipe with nothing in it must not hold up the other files.
        if (!st.isReg()) {
            var p = [_]sys.Poll{.{ .fd = f.fd.?, .want = .{ .in = true } }};
            if ((sys.poll(&p, 0) catch 1) == 0) return any;
        }
        const n = sys.read(f.fd.?, &buf) catch |e| {
            if (e != error.EAGAIN) core.dieErr(1, e, "error reading {f}", .{core.qa(f.title())});
            return any;
        };
        if (n == 0) return any;
        if (shown != f) f.header();
        any = true;
        f.at += n;
        core.out.write(buf[0..n]);
        core.out.flush();
        if (core.out.failed()) return any;
    }
}

/// See which file a name stands for now, and change to that one if it is another.
fn look(f: *File) void {
    const name = core.qa(f.title());
    // A pipe without a writer must not stop everything.
    const opened = sys.open(f.name, .{ .nonblock = true });
    const st = if (opened) |fd| sys.fstat(fd) else |e| e;
    if (st) |s| {
        const fd = opened catch unreachable;
        if (!fit(s)) {
            if (!f.unfit) {
                if (!(retry and by_name)) f.ignore = true;
                core.warn("{f} has been replaced with an untailable file{s}", .{ name, if (f.ignore) "; giving up on this name" else "" });
            }
            f.unfit = true;
            sys.close(fd);
            drop(f);
            f.failure = error.EISDIR;
            return;
        }
        if (f.fd != null and s.same(f.st)) return sys.close(fd);
        if (f.fd != null) {
            core.warn("{f} has been replaced;  following new file", .{name});
        } else if (f.failure != null and f.failure.? != error.ENOENT and !f.unfit) {
            core.warn("{f} has become accessible", .{name});
        } else core.warn("{f} has appeared;  following new file", .{name});
        drop(f);
        f.* = .{ .name = f.name, .fd = fd, .st = s };
        // Everything in the new file is new.
        f.st.size = 0;
        f.st.mtime = .{ .sec = 0, .nsec = 0 };
    } else |e| {
        if (opened) |fd| sys.close(fd) else |_| {}
        if (f.fd != null) core.fail(e, "{f} has become inaccessible", .{name}) else if ((f.failure == null or f.failure.? != e) and !f.unfit) core.fail(e, "{f}", .{name});
        drop(f);
        f.failure = e;
        f.unfit = false;
        if (!retry) f.ignore = true;
    }
}

fn drop(f: *File) void {
    if (f.fd) |fd| sys.close(fd);
    f.fd = null;
}
