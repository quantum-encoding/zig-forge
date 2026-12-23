//! zshred - overwrite files so that their old contents are hard to recover, as GNU
//! shred does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zshred [OPTION]... FILE...
    \\Overwrite the specified FILE(s) repeatedly, in order to make it harder
    \\for even very expensive hardware probing to recover the data.
    \\
    \\If FILE is -, shred standard output.
    \\
    \\  -f, --force         change permissions to allow writing if necessary
    \\  -n, --iterations=N  overwrite N times instead of the default (3)
    \\      --random-source=FILE  get random bytes from FILE
    \\  -s, --size=N        shred this many bytes (suffixes like K, M, G accepted)
    \\  -u                  deallocate and remove file after overwriting
    \\      --remove[=HOW]  like -u but give control on HOW to delete;  See below
    \\  -v, --verbose       show progress
    \\  -x, --exact         do not round file sizes up to the next full block;
    \\                        this is the default for non-regular files
    \\  -z, --zero          add a final overwrite with zeros to hide shredding
    \\      --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Delete FILE(s) if --remove (-u) is specified.  The default is not to remove
    \\the files because it is common to operate on device files like /dev/hda,
    \\and those files usually should not be removed.
    \\The optional HOW parameter indicates how to remove a directory entry:
    \\'unlink' => use a standard unlink call.
    \\'wipe' => also first obfuscate bytes in the name.
    \\'wipesync' => also sync each obfuscated byte to the device.
    \\The default mode is 'wipesync', but note it can be expensive.
    \\
    \\CAUTION: shred assumes the file system and hardware overwrite data in place.
    \\Although this is common, many platforms operate otherwise.  Also, backups
    \\and mirrors may contain unremovable copies that will let a shredded file
    \\be recovered later.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zshred", help, run);
}

const Remove = enum { none, unlink, wipe, wipesync };

var force = false;
var exact = false;
var verbose = false;
var zero = false;
var remove: Remove = .none;
var passes: usize = 3;
var size_limit: ?u64 = null;

// ── Random bytes ────────────────────────────────────────────────────────────

const Source = struct {
    /// A file named with --random-source.
    fd: ?sys.fd_t = null,
    name: []const u8 = "getrandom",
    csprng: std.Random.DefaultCsprng = undefined,

    fn init(path: ?[]const u8) Source {
        var s: Source = .{};
        if (path) |p| {
            s.name = p;
            s.fd = sys.open(p, .{}) catch |e| core.dieErr(1, e, "{f}", .{core.qf(p)});
            return s;
        }
        var seed: [std.Random.DefaultCsprng.secret_seed_length]u8 = undefined;
        sys.random(&seed) catch |e| core.dieErr(1, e, "getrandom", .{});
        s.csprng = .init(seed);
        return s;
    }

    fn fill(s: *Source, b: []u8) void {
        const fd = s.fd orelse return s.csprng.fill(b);
        const n = sys.readFull(fd, b) catch |e| core.dieErr(1, e, "{f}: read error", .{core.qf(s.name)});
        if (n < b.len) core.die(1, "{f}: end of file", .{core.qf(s.name)});
    }

    /// A number below `n`, all equally likely.
    fn below(s: *Source, n: usize) usize {
        if (n < 2) return 0;
        const top = std.math.maxInt(u64);
        const usable = top - top % n;
        // A source that never gives a usable number is not random; take any then.
        for (0..1000) |_| {
            var b: [8]u8 = undefined;
            s.fill(&b);
            const v = std.mem.readInt(u64, &b, .little);
            if (v < usable) return @intCast(v % n);
        }
        return 0;
    }
};

// ── The passes ──────────────────────────────────────────────────────────────

/// What a pass writes: 12 bits repeated, with bit 0x1000 flipping the first bit of
/// every sector, or random bytes.
const random_pass = -1;

/// Groups of passes in order of value: a negative number is that many random ones, a
/// positive one is followed by that many patterns. The end is 0.
const patterns = [_]i32{
    -2,
    2,      0x000,  0xFFF,
    2,      0x555,  0xAAA,
    -1,
    6,      0x249,  0x492, 0x6DB, 0x924, 0xB6D, 0xDB6,
    12,     0x111,  0x222, 0x333, 0x444, 0x666, 0x777, 0x888, 0x999, 0xBBB, 0xCCC, 0xDDD, 0xEEE,
    -1,
    8,      0x1000, 0x1249, 0x1492, 0x16DB, 0x1924, 0x1B6D, 0x1DB6, 0x1FFF,
    14,     0x1111, 0x1222, 0x1333, 0x1444, 0x1555, 0x1666, 0x1777, 0x1888, 0x1999, 0x1AAA, 0x1BBB,
    0x1CCC, 0x1DDD, 0x1EEE,
    -1,
    0,
};

/// Choose the passes and shuffle them, with random ones first, last and spread evenly.
fn plan(d: []i32, s: *Source) void {
    if (d.len == 0) return;
    var i: usize = 0;
    var top: usize = 0;
    var randoms: usize = 0;
    var n = d.len;
    while (true) {
        const k = patterns[i];
        i += 1;
        if (k == 0) {
            i = 0;
        } else if (k < 0) {
            const c: usize = @intCast(-k);
            randoms += @min(c, n);
            if (c >= n) break;
            n -= c;
        } else {
            var c: usize = @intCast(k);
            if (c <= n) {
                @memcpy(d[top..][0..c], patterns[i..][0..c]);
                top += c;
                i += c;
                n -= c;
            } else if (n < 2 or 3 * n < c) {
                randoms += n;
                break;
            } else {
                while (n > 0) : ({
                    i += 1;
                    c -= 1;
                }) if (n == c or s.below(c) < n) {
                    d[top] = patterns[i];
                    top += 1;
                    n -= 1;
                };
                break;
            }
        }
        if (n == 0) break;
    }
    // Step through the list handing out the random passes at even distances.
    const step = randoms - 1;
    var owed = step;
    for (0..d.len) |at| {
        if (owed <= step) {
            owed += d.len - 1;
            if (top < d.len) d[top] = d[at];
            top += 1;
            d[at] = random_pass;
        } else {
            std.mem.swap(i32, &d[at], &d[at + s.below(top - at)]);
        }
        owed -= step;
    }
}

fn fillPattern(p: i32, b: []u8) void {
    var bits: u32 = @as(u32, @intCast(p)) & 0xfff;
    bits |= bits << 12;
    const three = [3]u8{ @truncate(bits >> 4), @truncate(bits >> 8), @truncate(bits) };
    for (b, 0..) |*x, i| x.* = three[i % 3];
    if (p & 0x1000 != 0) {
        var i: usize = 0;
        while (i < b.len) : (i += 512) b[i] ^= 0x80;
    }
}

/// Lengths that are whole pages, for direct output; the first also whole patterns.
const pattern_len = 60 * 1024;
const random_len = 64 * 1024;
var buf: [random_len]u8 align(std.heap.page_size_max) = undefined;

const Shred = struct {
    fd: sys.fd_t,
    name: core.Quoted,
    src: *Source,
    /// Unknown for a device that does not tell, until the end is found.
    size: ?u64,
    failed: bool = false,

    fn complain(s: *Shred, e: sys.Error, comptime fmt: []const u8, args: anytype) void {
        core.fail(e, "{f}: " ++ fmt, .{s.name} ++ args);
        s.failed = true;
    }

    /// One pass over the file. False when going on makes no sense.
    fn pass(s: *Shred, p: i32, k: usize, total: usize) bool {
        const full: usize = if (p < 0) random_len else pattern_len;
        // Direct output shows errors of the medium at once and spares the cache.
        var direct = !(s.size != null and s.size.? < full);
        if (direct) sys.setFlags(s.fd, .{ .direct = true }, true) catch {
            direct = false;
        };
        defer if (direct) sys.setFlags(s.fd, .{ .direct = true }, false) catch {};
        _ = sys.seek(s.fd, 0, .set) catch |e| {
            s.complain(e, "cannot rewind", .{});
            return false;
        };
        if (p >= 0) fillPattern(p, buf[0..full]);
        var what: [16]u8 = undefined;
        const label = if (p < 0) "random" else std.fmt.bufPrint(&what, "{x:0>2}{x:0>2}{x:0>2}", .{ buf[0], buf[1], buf[2] }) catch unreachable;
        if (total > 0) core.warn("{f}: pass {d}/{d} ({s})...", .{ s.name, k, total, label });

        var last = sys.now(.mono).sec;
        var shown = false;
        var at: u64 = 0;
        while (s.size == null or at < s.size.?) {
            const len: usize = if (s.size) |z| @intCast(@min(z - at, full)) else full;
            if (p < 0) s.src.fill(buf[0..len]);
            var n: usize = 0;
            while (n < len) {
                const e: sys.Error = if (sys.write(s.fd, buf[n..len])) |r| e: {
                    n += r;
                    if (r > 0) continue;
                    break :e error.ENOSPC;
                } else |e| e;
                if (s.size == null and e == error.ENOSPC) {
                    s.size = at + n;
                    break;
                }
                if (direct and e == error.EINVAL) {
                    // Not every file system or length allows direct output.
                    sys.setFlags(s.fd, .{ .direct = true }, false) catch {};
                    direct = false;
                    continue;
                }
                s.complain(e, "error writing at offset {d}", .{at + n});
                // On a failing disk, go on after the bad sector.
                const next = (n | 511) + 1;
                if (e != error.EIO or s.size == null or next >= len) return false;
                _ = sys.seek(s.fd, @intCast(at + next), .set) catch |x| {
                    s.complain(x, "lseek failed", .{});
                    return false;
                };
                n = next;
            }
            at += n;
            if (at > std.math.maxInt(i64)) {
                core.warn("{f}: file too large", .{s.name});
                s.failed = true;
                return false;
            }
            const now = sys.now(.mono).sec;
            if (total > 0 and (now - last >= 5 or (shown and at == s.size))) {
                last = now;
                shown = true;
                s.progress(k, total, label, at);
                if (!s.sync(s.fd, s.name)) return false;
            }
        }
        return s.sync(s.fd, s.name);
    }

    fn progress(s: *Shred, k: usize, total: usize, label: []const u8, at: u64) void {
        var a: [16]u8 = undefined;
        var b: [16]u8 = undefined;
        const done = unit(&a, at);
        if (s.size) |z| {
            const pct = if (z == 0) 100 else @as(u128, at) * 100 / z;
            core.warn("{f}: pass {d}/{d} ({s})...{s}/{s} {d}%", .{ s.name, k, total, label, done, unit(&b, z), pct });
        } else core.warn("{f}: pass {d}/{d} ({s})...{s}", .{ s.name, k, total, label, done });
    }

    /// Bring what was written to the medium. False when it could not be.
    fn sync(s: *Shred, fd: sys.fd_t, name: core.Quoted) bool {
        const e = settle(fd) orelse return true;
        core.fail(e[1], "{f}: {s} failed", .{ name, e[0] });
        s.failed = true;
        return e[1] == error.EIO;
    }

    fn unit(b: *[16]u8, n: u64) []const u8 {
        const t = core.size.human(b[0..14], n, false);
        if (n < 1024) return std.fmt.bufPrint(b, "{d}B", .{n}) catch unreachable;
        b[t.len] = 'i';
        b[t.len + 1] = 'B';
        return b[0 .. t.len + 2];
    }
};

fn ignorable(e: sys.Error) bool {
    return e == error.EINVAL or e == error.EBADF or e == error.EISDIR;
}

fn settle(fd: sys.fd_t) ?struct { []const u8, sys.Error } {
    if (sys.fdatasync(fd)) |_| return null else |e| if (!ignorable(e)) return .{ "fdatasync", e };
    if (sys.fsync(fd)) |_| return null else |e| if (!ignorable(e)) return .{ "fsync", e };
    sys.syncAll();
    return null;
}

// ── One operand ─────────────────────────────────────────────────────────────

fn wipe(fd: sys.fd_t, name: core.Quoted, src: *Source) bool {
    const st = sys.fstat(fd) catch |e| {
        core.fail(e, "{f}: fstat failed", .{name});
        return false;
    };
    const kind = st.kind();
    if ((kind == sys.S.IFCHR and sys.isatty(fd)) or kind == sys.S.IFIFO or kind == sys.S.IFSOCK) {
        core.warn("{f}: invalid file type", .{name});
        return false;
    }
    const block: u64 = if (st.blksize == 0) 512 else st.blksize;
    var s: Shred = .{ .fd = fd, .name = name, .src = src, .size = size_limit };
    // The real length of a small file first gets passes of its own: some file
    // systems keep such contents apart from the block that rounding up reaches.
    var small: u64 = 0;
    if (size_limit) |n| {
        if (st.isReg() and st.size < @min(block, n)) small = st.size;
    } else if (st.isReg()) {
        s.size = st.size;
        if (!exact) {
            if (st.size < block) small = st.size;
            s.size = @min(std.math.maxInt(i64), std.mem.alignForward(u64, st.size, block));
        }
    } else {
        s.size = sys.seek(fd, 0, .end) catch 0;
        if (s.size == 0) s.size = null;
    }

    const list = core.alloc(i32, passes);
    plan(list, src);
    const count = passes + @intFromBool(zero);
    const real = s.size;
    for ([_]bool{ true, false }) |first| {
        if (first and small == 0) continue;
        s.size = if (first) small else real;
        if (s.size) |n| if (n == 0) continue;
        for (0..count) |i| {
            const p = if (i < passes) list[i] else 0;
            if (!s.pass(p, i + 1, if (verbose and !first) count else 0)) return false;
        }
    }
    if (remove != .none) sys.truncate(fd, 0) catch |e| if (st.isReg()) {
        core.fail(e, "{f}: error truncating", .{name});
        return false;
    };
    return !s.failed;
}

fn file(path: []const u8, src: *Source) bool {
    const name = core.qf(path);
    const how: sys.Open = .{ .mode = .w, .noctty = true };
    const fd = sys.open(path, how) catch |e| (if (e == error.EACCES and force) f: {
        sys.chmodAt(sys.cwd, path, 0o200) catch break :f error.EACCES;
        break :f sys.open(path, how);
    } else e) catch |x| {
        core.fail(x, "{f}: failed to open for writing", .{name});
        return false;
    };
    var ok = wipe(fd, name, src);
    sys.closeChecked(fd) catch |e| {
        core.fail(e, "{f}: failed to close", .{name});
        ok = false;
    };
    return if (ok and remove != .none) unname(path) else ok;
}

const letters = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_.";

/// The next name of the same length; false after the last.
fn nextName(b: []u8) bool {
    var i = b.len;
    while (i > 0) {
        i -= 1;
        const k = std.mem.indexOfScalar(u8, letters, b[i]).?;
        if (k + 1 < letters.len) {
            b[i] = letters[k + 1];
            return true;
        }
        b[i] = letters[0];
    }
    return false;
}

fn moveNew(a: []const u8, b: []const u8) sys.Error!void {
    sys.renameAt(sys.cwd, a, sys.cwd, b, .noreplace) catch |e| {
        if (e != error.ENOSYS and e != error.EINVAL and e != error.EOPNOTSUPP) return e;
        // Without that kind of rename, look first.
        if (sys.lstat(b)) |_| return error.EEXIST else |x| if (x != error.ENOENT) return x;
        return sys.renameAt(sys.cwd, a, sys.cwd, b, .replace);
    };
}

/// Remove a name after renaming it over and over to shorter names of zeros, so that
/// the directory does not keep the old one.
fn unname(path: []const u8) bool {
    const shown = core.qf(path);
    const bare = std.mem.trimEnd(u8, path, "/");
    const base = if (std.mem.lastIndexOfScalar(u8, bare, '/')) |k| k + 1 else 0;
    const dir = if (base == 0) "." else bare[0..base];
    const dfd: ?sys.fd_t = if (remove == .wipesync) sys.open(dir, .{ .directory = true, .noctty = true, .nonblock = true }) catch null else null;
    defer if (dfd) |d| sys.close(d);
    var ok = true;
    if (verbose) core.warn("{f}: removing", .{shown});
    var old: []const u8 = path;
    if (remove != .unlink) {
        var len = bare.len - base;
        while (len > 0) : (len -= 1) {
            const new = core.alloc(u8, base + len);
            @memcpy(new[0..base], bare[0..base]);
            @memset(new[base..], letters[0]);
            const moved = while (true) {
                if (moveNew(old, new)) |_| break true else |e| if (e != error.EEXIST or !nextName(new[base..])) break false;
            };
            if (!moved) continue;
            if (dfd) |d| if (!settled(d, dir)) {
                ok = false;
            };
            if (verbose) core.warn("{f}: renamed to {s}", .{ if (old.ptr == path.ptr) shown else core.Quoted{ .s = old, .style = .shell_escape }, new });
            old = new;
        }
    }
    sys.unlinkAt(sys.cwd, old) catch |e| {
        core.fail(e, "{f}: failed to remove", .{shown});
        return false;
    };
    if (verbose) core.warn("{f}: removed", .{shown});
    if (dfd) |d| if (!settled(d, dir)) {
        ok = false;
    };
    return ok;
}

fn settled(fd: sys.fd_t, dir: []const u8) bool {
    const e = settle(fd) orelse return true;
    core.fail(e[1], "{f}: {s} failed", .{ core.qf(dir), e[0] });
    return false;
}

fn run(args: []const []const u8) u8 {
    const O = enum { exact, force, iterations, source, size, u, remove, verbose, zero, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .exact, .s = 'x', .l = "exact" },
        .{ .id = .force, .s = 'f', .l = "force" },
        .{ .id = .iterations, .s = 'n', .l = "iterations", .arg = .required },
        .{ .id = .size, .s = 's', .l = "size", .arg = .required },
        .{ .id = .source, .l = "random-source", .arg = .required },
        .{ .id = .u, .s = 'u' },
        .{ .id = .remove, .l = "remove", .arg = .optional },
        .{ .id = .verbose, .s = 'v', .l = "verbose" },
        .{ .id = .zero, .s = 'z', .l = "zero" },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var source: ?[]const u8 = null;
    while (p.next()) |x| switch (x.id) {
        .exact => exact = true,
        .force => force = true,
        .iterations => {
            const n = core.size.parse(x.value.?, &.{}) catch core.die(1, "invalid number of passes: {f}", .{core.q(x.value.?)});
            if (!std.ascii.isDigit(x.value.?[x.value.?.len - 1])) core.die(1, "invalid number of passes: {f}", .{core.q(x.value.?)});
            if (n > std.math.maxInt(u32)) core.dieErr(1, error.EOVERFLOW, "invalid number of passes: {f}", .{core.q(x.value.?)});
            passes = @intCast(n);
        },
        .size => {
            const v = x.value.?;
            const n = core.size.parse(v, &.{ .{ "b", 512 }, .{ "c", 1 } }) catch |e| switch (e) {
                error.Overflow => core.dieErr(1, error.EOVERFLOW, "invalid file size: {f}", .{core.q(v)}),
                else => core.die(1, "invalid file size: {f}", .{core.q(v)}),
            };
            if (n == 0) core.dieErr(1, error.ERANGE, "invalid file size: {f}", .{core.q(v)});
            if (n > std.math.maxInt(i64)) core.dieErr(1, error.EOVERFLOW, "invalid file size: {f}", .{core.q(v)});
            size_limit = n;
        },
        .source => {
            if (source != null and !std.mem.eql(u8, source.?, x.value.?)) core.die(1, "multiple random sources specified", .{});
            source = x.value;
        },
        .u => remove = .wipesync,
        .remove => remove = if (x.value) |v| core.opts.choice(Remove, "--remove", v, &.{
            .{ "unlink", .unlink }, .{ "wipe", .wipe }, .{ "wipesync", .wipesync },
        }, 1) else .wipesync,
        .verbose => verbose = true,
        .zero => zero = true,
        .help => core.help(),
        .version => core.version(),
    };
    const files = p.operands.items;
    if (files.len == 0) core.usageErr(1, "missing file operand", .{});
    var src: Source = .init(source);
    var ok = true;
    for (files) |f| {
        const good = if (!std.mem.eql(u8, f, "-")) file(f, &src) else out: {
            if (sys.isAppend(1)) {
                core.warn("{f}: cannot shred append-only file descriptor", .{core.qf(f)});
                break :out false;
            }
            break :out wipe(1, core.qf(f), &src);
        };
        if (!good) ok = false;
    }
    return if (ok) 0 else 1;
}
