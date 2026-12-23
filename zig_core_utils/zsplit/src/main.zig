//! zsplit - split a file into pieces, as GNU split does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const text = core.text;
const proc = core.proc;

pub const std_options = core.std_options;

const help =
    \\Usage: zsplit [OPTION]... [FILE [PREFIX]]
    \\Output pieces of FILE to PREFIXaa, PREFIXab, ...;
    \\default size is 1000 lines, and default PREFIX is 'x'.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\  -a, --suffix-length=N   generate suffixes of length N (default 2)
    \\      --additional-suffix=SUFFIX  append an additional SUFFIX to file names
    \\  -b, --bytes=SIZE        put SIZE bytes per output file
    \\  -C, --line-bytes=SIZE   put at most SIZE bytes of records per output file
    \\  -d                      use numeric suffixes starting at 0, not alphabetic
    \\      --numeric-suffixes[=FROM]  same as -d, but allow setting the start value
    \\  -x                      use hex suffixes starting at 0, not alphabetic
    \\      --hex-suffixes[=FROM]  same as -x, but allow setting the start value
    \\  -e, --elide-empty-files  do not generate empty output files with '-n'
    \\      --filter=COMMAND    write to shell COMMAND; file name is $FILE
    \\  -l, --lines=NUMBER      put NUMBER lines/records per output file
    \\  -n, --number=CHUNKS     generate CHUNKS output files; see below
    \\  -t, --separator=SEP     use SEP instead of newline as the record separator;
    \\                            '\0' (zero) specifies the NUL character
    \\  -u, --unbuffered        immediately copy input to output with '-n r/...'
    \\      --verbose           print a diagnostic just before each output file is
    \\                            opened
    \\      --help              display this help and exit
    \\      --version           output version information and exit
    \\
    \\SIZE is an integer and optional unit: K, M, G, T, P, E, Z, Y, R, Q (powers of
    \\1024) or KB, MB, ... (powers of 1000). KiB=K, MiB=M, and so on.
    \\
    \\CHUNKS may be:
    \\  N       split into N files based on size of input
    \\  K/N     output Kth of N to standard output
    \\  l/N     split into N files without splitting lines/records
    \\  l/K/N   output Kth of N to standard output without splitting lines/records
    \\  r/N     like 'l' but use round robin distribution
    \\  r/K/N   likewise but only output Kth of N to standard output
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zsplit", help, run);
}

const O = enum { suffix_length, additional, bytes, line_bytes, digits, numeric, x, hex, elide, filter, lines, number, separator, unbuffered, verbose, count, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .suffix_length, .s = 'a', .l = "suffix-length", .arg = .required },
    .{ .id = .additional, .l = "additional-suffix", .arg = .required },
    .{ .id = .bytes, .s = 'b', .l = "bytes", .arg = .required },
    .{ .id = .line_bytes, .s = 'C', .l = "line-bytes", .arg = .required },
    .{ .id = .digits, .s = 'd' },
    .{ .id = .numeric, .l = "numeric-suffixes", .arg = .optional },
    .{ .id = .x, .s = 'x' },
    .{ .id = .hex, .l = "hex-suffixes", .arg = .optional },
    .{ .id = .elide, .s = 'e', .l = "elide-empty-files" },
    .{ .id = .filter, .l = "filter", .arg = .required },
    .{ .id = .lines, .s = 'l', .l = "lines", .arg = .required },
    .{ .id = .number, .s = 'n', .l = "number", .arg = .required },
    .{ .id = .separator, .s = 't', .l = "separator", .arg = .required },
    .{ .id = .unbuffered, .s = 'u', .l = "unbuffered" },
    .{ .id = .verbose, .l = "verbose" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
} ++ digits: {
    var d: [10]P.Opt = undefined;
    for (&d, "0123456789") |*o, c| o.* = .{ .id = .count, .s = c };
    break :digits d;
};

const Way = enum { lines, bytes, line_bytes, chunk_bytes, chunk_lines, chunk_robin };

const max = std.math.maxInt(u64);

var in_name: []const u8 = "-";
var in_stat: sys.Stat = undefined;
var elide = false;
var verbose = false;
var unbuffered = false;
var filter: ?[]const u8 = null;
var eol: u8 = '\n';
var names: Names = .{};
var buf: [131072]u8 = undefined;

fn run(args: []const []const u8) u8 {
    core.text.guardStandard();
    var way: ?Way = null;
    var n: u64 = 0;
    var k: u64 = 0;
    var by_digits = false;
    var digits_arg: usize = 0;
    var suffix_length: u64 = 0;
    var from: ?[]const u8 = null;
    var separator: ?u8 = null;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .suffix_length => suffix_length = switch (text.number(o.value.?)) {
            .value => |v| v,
            .huge => max,
            .invalid => core.die(1, "invalid suffix length: {f}", .{core.q(o.value.?)}),
        },
        .additional => {
            const v = o.value.?;
            if (std.mem.indexOfScalar(u8, v, '/') != null)
                core.usageErr(1, "invalid suffix {f}, contains directory separator", .{core.q(v)});
            names.extra = v;
        },
        .bytes, .line_bytes => {
            if (way != null) twoWays();
            way = if (o.id == .bytes) .bytes else .line_bytes;
            n = if (o.id == .bytes) text.amount(o.value.?, "bytes") else text.amount(o.value.?, "lines");
        },
        .lines => {
            if (way != null) twoWays();
            way = .lines;
            n = whole(o.value.?, "lines");
        },
        .number => {
            if (way != null) twoWays();
            way = chunks(o.value.?, &k, &n);
        },
        .count => {
            if (way != null and !by_digits) twoWays();
            way = .lines;
            // Digits of one argument make one number; a later argument starts again.
            if (digits_arg != p.i) n = 0;
            digits_arg = p.i;
            by_digits = true;
            const a = args[p.i - 1];
            const all = std.math.mul(u64, n, 10) catch max;
            n = std.math.add(u64, all, a[a.len - p.cluster.len - 1] - '0') catch max;
            if (n == max) core.die(1, "line count option -{s} is too large", .{a[1 .. a.len - p.cluster.len]});
        },
        .digits, .numeric, .x, .hex => {
            const hex = o.id == .x or o.id == .hex;
            names.alphabet = if (hex) "0123456789abcdef" else "0123456789";
            if (o.value) |v| {
                if (std.mem.indexOfNone(u8, v, names.alphabet) != null)
                    core.usageErr(1, "{f}: invalid start value for {s} suffix", .{ core.q(v), if (hex) "hexadecimal" else "numerical" });
                const t = std.mem.trimStart(u8, v, "0");
                from = if (t.len == 0 and v.len > 0) "0" else t;
            }
        },
        .elide => elide = true,
        .filter => filter = o.value.?,
        .separator => {
            const v = o.value.?;
            if (v.len == 0) core.die(1, "empty record separator", .{});
            const c = if (std.mem.eql(u8, v, "\\0")) 0 else if (v.len == 1) v[0] else core.die(1, "multi-character separator {f}", .{core.q(v)});
            if (separator != null and separator != c) core.die(1, "multiple separator characters specified", .{});
            separator = c;
        },
        .unbuffered => unbuffered = true,
        .verbose => verbose = true,
        .help => core.help(),
        .version => core.version(),
    };
    if (k != 0 and filter != null) core.usageErr(1, "--filter does not process a chunk extracted to stdout", .{});
    if (way == null) n = 1000;
    if (n == 0) {
        core.warn("invalid number of {s}: {f}", .{ if (way == .bytes) "bytes" else "lines", core.q("0") });
        if (by_digits) core.usage(1) else core.exit(1);
    }
    const how = way orelse .lines;
    if (separator) |c| eol = c;
    const chunked = how == .chunk_bytes or how == .chunk_lines or how == .chunk_robin;
    names.setLength(suffix_length, from, if (chunked) n else null);

    const operands = p.operands.items;
    if (operands.len > 2) core.usageErr(1, "extra operand {f}", .{core.q(operands[2])});
    if (operands.len > 0) in_name = operands[0];
    if (operands.len > 1) names.setPrefix(operands[1]);
    if (from) |f| {
        if (f.len > names.places.len) core.usageErr(1, "numerical suffix start value is too large for the suffix length", .{});
        names.startAt(f);
    }

    const fd = if (std.mem.eql(u8, in_name, "-")) 0 else sys.open(in_name, .{}) catch |e|
        core.dieErr(1, e, "cannot open {f} for reading", .{core.qa(in_name)});
    in_stat = sys.fstat(fd) catch |e| inputFailed(e);
    // A filter that stops reading must not end this program.
    if (filter != null) sys.onSignal(proc.sig("PIPE"), .ignore) catch |e| core.dieErr(1, e, "cannot ignore broken pipes", .{});
    switch (how) {
        .lines => byLines(fd, n),
        .bytes => byBytes(fd, n),
        .line_bytes => byLineBytes(fd, n),
        .chunk_bytes, .chunk_lines => {
            const in = sized(fd);
            const c: Chunks = .{ .size = in.size, .n = n };
            if (how == .chunk_bytes) {
                if (k == 0) chunkBytes(in.fd, c) else oneChunkBytes(in, c, k);
            } else {
                if (k == 0) chunkLines(in.fd, c) else oneChunkLines(in, c, k);
            }
        },
        .chunk_robin => if (k == 0) robin(fd, n) else oneRobin(fd, k, n),
    }
    return 0;
}

fn twoWays() noreturn {
    core.usageErr(1, "cannot split in more than one way", .{});
}

fn inputFailed(e: sys.Error) noreturn {
    core.dieErr(1, e, "{f}", .{core.qf(in_name)});
}

fn whole(v: []const u8, comptime what: []const u8) u64 {
    return switch (text.number(v)) {
        .value => |n| n,
        .huge => max,
        .invalid => core.die(1, "invalid number of " ++ what ++ ": {f}", .{core.q(v)}),
    };
}

/// Read N, K/N and the same after "l/" or "r/".
fn chunks(arg: []const u8, k: *u64, n: *u64) Way {
    var v = std.mem.trimStart(u8, arg, " \t\n\r\x0b\x0c");
    var way: Way = .chunk_bytes;
    if (std.mem.startsWith(u8, v, "l/") or std.mem.startsWith(u8, v, "r/")) {
        way = if (v[0] == 'l') .chunk_lines else .chunk_robin;
        v = v[2..];
    }
    if (std.mem.indexOfScalar(u8, v, '/')) |slash| {
        const first = text.number(v[0..slash]);
        if (first == .invalid) _ = whole(v, "chunks");
        n.* = whole(v[slash + 1 ..], "chunks");
        if (n.* == 0) core.die(1, "invalid number of chunks: {f}", .{core.q(v[slash + 1 ..])});
        k.* = if (first == .value) first.value else max;
        if (k.* == 0 or k.* > n.*) core.die(1, "invalid chunk number: {f}", .{core.q(v[0..slash])});
    } else {
        n.* = whole(v, "chunks");
        if (n.* == 0) core.die(1, "invalid number of chunks: {f}", .{core.q(v)});
    }
    return way;
}

// ── Names ───────────────────────────────────────────────────────────────────

const Names = struct {
    prefix: std.ArrayListUnmanaged(u8) = .empty,
    alphabet: []const u8 = "abcdefghijklmnopqrstuvwxyz",
    /// The suffix, as positions in the alphabet.
    places: []usize = &.{},
    extra: []const u8 = "",
    /// Make suffixes longer when they run out, in a way that keeps names sorted.
    grow: bool = true,
    started: bool = false,

    fn setPrefix(x: *Names, s: []const u8) void {
        x.prefix.clearRetainingCapacity();
        x.prefix.appendSlice(core.arena, s) catch core.oom();
    }

    fn setLength(x: *Names, asked: u64, from: ?[]const u8, files: ?u64) void {
        x.setPrefix("x");
        var need: u64 = 0;
        if (files) |n| {
            var last = n - 1;
            if (from) |f| if (std.fmt.parseInt(u64, f, 10) catch null) |start| {
                if (start < n) last +|= start;
            };
            need = 1;
            while (last >= x.alphabet.len) : (last /= x.alphabet.len) need += 1;
            x.grow = false;
        }
        if (from != null or asked != 0) x.grow = false;
        if (asked != 0 and asked < need) core.die(1, "the suffix length needs to be at least {d}", .{need});
        const len = if (asked != 0) asked else @max(2, need);
        // No system has names nearly this long; opening the file will say so.
        x.zero(@intCast(@min(len, 1 << 20)));
    }

    fn zero(x: *Names, len: usize) void {
        x.places = core.alloc(usize, len);
        @memset(x.places, 0);
    }

    fn startAt(x: *Names, from: []const u8) void {
        for (from, x.places[x.places.len - from.len ..]) |c, *d| d.* = std.mem.indexOfScalar(u8, x.alphabet, c).?;
    }

    fn next(x: *Names) []const u8 {
        if (x.started) x.advance();
        x.started = true;
        const s = core.alloc(u8, x.places.len);
        for (x.places, s) |d, *c| c.* = x.alphabet[d];
        return std.mem.concat(core.arena, u8, &.{ x.prefix.items, s, x.extra }) catch core.oom();
    }

    fn advance(x: *Names) void {
        var i = x.places.len;
        while (i > 0) {
            i -= 1;
            x.places[i] += 1;
            if (i == 0 and x.grow and x.places[0] == x.alphabet.len - 1) {
                // After "xyz" comes "xzaaa": the last letter becomes part of the prefix.
                x.prefix.append(core.arena, x.alphabet[x.places[0]]) catch core.oom();
                return x.zero(x.places.len + 1);
            }
            if (x.places[i] < x.alphabet.len) return;
            x.places[i] = 0;
        }
        core.die(1, "output file suffixes exhausted", .{});
    }
};

// ── Output files ────────────────────────────────────────────────────────────

const Piece = struct {
    name: []const u8 = "",
    fd: ?sys.fd_t = null,
    pid: ?sys.pid_t = null,
    /// The filter has stopped reading; what is meant for it is dropped.
    deaf: bool = false,

    fn write(f: *Piece, b: []const u8) void {
        if (f.deaf or b.len == 0) return;
        sys.writeAll(f.fd.?, b) catch |e| {
            if (f.pid == null or e != error.EPIPE) core.dieErr(1, e, "{f}", .{core.qf(f.name)});
            f.deaf = true;
        };
    }

    fn close(f: *Piece) void {
        if (f.fd) |fd| sys.closeChecked(fd) catch |e| core.dieErr(1, e, "{f}", .{core.qf(f.name)});
        f.fd = null;
        const pid = f.pid orelse return;
        f.pid = null;
        const w = sys.wait(pid, .{}, false) catch |e| core.dieErr(1, e, "waiting for child process", .{});
        switch (w.?.exit) {
            .exited => |c| if (c != 0) core.die(c, "with FILE={s}, exit {d} from command: {s}", .{ f.name, c, filter.? }),
            .signaled => |s| if (s != proc.sig("PIPE"))
                core.die(@truncate(@as(u32, 128) + s), "with FILE={s}, signal {s} from command: {s}", .{ f.name, proc.signalName(@intCast(s)) orelse "?", filter.? }),
            else => {},
        }
    }
};

fn openPiece(name: []const u8) sys.Error!Piece {
    if (filter) |command| return startFilter(name, command);
    if (verbose) {
        core.out.print("creating file {f}\n", .{core.qa(name)});
        core.out.flush();
    }
    const fd = try sys.open(name, .{ .mode = .w, .create = true });
    const st = sys.fstat(fd) catch |e| core.dieErr(1, e, "failed to stat {f}", .{core.qa(name)});
    if (st.same(in_stat)) core.die(1, "{f} would overwrite input; aborting", .{core.qa(name)});
    // Emptied only now, when it is known not to be the input.
    sys.truncate(fd, 0) catch |e| if (st.isReg()) core.dieErr(1, e, "{f}: error truncating", .{core.qf(name)});
    return .{ .name = name, .fd = fd };
}

fn startFilter(name: []const u8, command: []const u8) sys.Error!Piece {
    if (verbose) {
        core.out.print("executing with FILE={f}\n", .{core.qf(name)});
        core.out.flush();
    }
    const shell = core.getenv("SHELL") orelse "/bin/sh";
    const base = shell[if (std.mem.lastIndexOfScalar(u8, shell, '/')) |i| i + 1 else 0..];
    const argv = core.arena.allocSentinel(?[*:0]const u8, 3, null) catch core.oom();
    argv[0] = core.dupeZ(base);
    argv[1] = "-c";
    argv[2] = core.dupeZ(command);
    var env: std.ArrayListUnmanaged(?[*:0]const u8) = .empty;
    for (core.environ) |e| if (!std.mem.startsWith(u8, std.mem.span(e.?), "FILE=")) env.append(core.arena, e) catch core.oom();
    env.append(core.arena, core.dupeZ(std.mem.concat(core.arena, u8, &.{ "FILE=", name }) catch core.oom())) catch core.oom();
    const envp = env.toOwnedSliceSentinel(core.arena, null) catch core.oom();

    const p = sys.pipe() catch |e| core.dieErr(1, e, "failed to create pipe", .{});
    core.out.flush();
    const pid = sys.fork() catch |e| core.dieErr(1, e, "fork system call failed", .{});
    if (pid == 0) {
        sys.dup2(p[0], 0) catch |e| core.dieErr(1, e, "moving input pipe", .{});
        sys.onSignal(proc.sig("PIPE"), .default) catch {};
        const e = sys.execve(shell, argv.ptr, envp.ptr);
        core.dieErr(1, e, "failed to run command: \"{s} -c {s}\"", .{ shell, command });
    }
    sys.close(p[0]);
    return .{ .name = name, .fd = p[1], .pid = pid };
}

/// The files made one after another.
const Series = struct {
    now: Piece = .{},
    made: u64 = 0,

    fn start(s: *Series) void {
        s.now.close();
        s.made += 1;
        const name = names.next();
        s.now = openPiece(name) catch |e| core.dieErr(1, e, "{f}", .{core.qf(name)});
    }

    /// Make the files still missing, empty, so that old ones do not survive.
    fn finish(s: *Series, n: u64) void {
        if (!elide) while (s.made < n) s.start();
        s.now.close();
    }
};

fn readIn(fd: sys.fd_t) []const u8 {
    return buf[0 .. sys.read(fd, &buf) catch |e| inputFailed(e)];
}

// ── Pieces of a given size ──────────────────────────────────────────────────

fn byBytes(fd: sys.fd_t, n: u64) void {
    var s: Series = .{};
    var left: u64 = 0;
    while (true) {
        var data = readIn(fd);
        if (data.len == 0) break;
        while (data.len > 0) {
            if (left == 0) {
                s.start();
                left = n;
            }
            const k: usize = @intCast(@min(left, data.len));
            s.now.write(data[0..k]);
            data = data[k..];
            left -= k;
        }
    }
    s.now.close();
}

fn byLines(fd: sys.fd_t, n: u64) void {
    var s: Series = .{};
    var left: u64 = 0;
    while (true) {
        var data = readIn(fd);
        if (data.len == 0) break;
        var have: u64 = text.count(data, eol);
        while (data.len > 0) {
            if (left == 0) {
                s.start();
                left = n;
            }
            const full = have >= left;
            const k = if (full) text.afterNth(data, eol, @intCast(left)) else data.len;
            s.now.write(data[0..k]);
            data = data[k..];
            const lines = if (full) left else have;
            left -= lines;
            have -= lines;
        }
    }
    s.now.close();
}

/// Whole lines while they fit in `n` bytes; a line longer than that is broken up.
fn byLineBytes(fd: sys.fd_t, n: u64) void {
    var s: Series = .{};
    var held: std.ArrayListUnmanaged(u8) = .empty; // start of a line that may not fit
    var used: u64 = 0; // bytes written to this file
    var whole_line = false; // this file has a line end
    while (true) {
        var data = readIn(fd);
        if (data.len == 0) break;
        while (data.len > 0) {
            const room = n - used - held.items.len;
            const part = data[0..@intCast(@min(room, data.len))];
            data = data[part.len..];
            const end = if (std.mem.lastIndexOfScalar(u8, part, eol)) |i| i + 1 else 0;
            // Without a line end in this file there is nothing to keep together.
            const k = if (end > 0) end else if (whole_line) 0 else part.len;
            if (k > 0 or (held.items.len > 0 and !whole_line)) {
                if (used == 0) s.start();
                s.now.write(held.items);
                s.now.write(part[0..k]);
                used += held.items.len + k;
                held.clearRetainingCapacity();
                whole_line = whole_line or end > 0;
            }
            held.appendSlice(core.arena, part[k..]) catch core.oom();
            if (part.len == room) {
                used = 0;
                whole_line = false;
                // What was held back starts the next file, and fits in it.
            }
        }
    }
    if (held.items.len > 0) {
        if (used == 0) s.start();
        s.now.write(held.items);
    }
    s.now.close();
}

// ── A given number of pieces ────────────────────────────────────────────────

const Chunks = struct {
    size: u64,
    n: u64,

    /// Where chunk `k` ends, counted from 1; the first ones take the remainder.
    fn end(c: Chunks, k: u64) u64 {
        return k * (c.size / c.n) + @min(k, c.size % c.n);
    }
};

const Sized = struct { fd: sys.fd_t, start: u64, size: u64 };

/// Find how much there is to read. Input that cannot tell is copied to a file.
fn sized(fd: sys.fd_t) Sized {
    if (in_stat.isReg()) if (sys.seek(fd, 0, .cur)) |at| {
        // A small size may be that of a file the kernel makes up while it is read.
        if (in_stat.size > 4096) return .{ .fd = fd, .start = at, .size = in_stat.size -| at };
    } else |_| {};
    if (in_stat.isDevice()) if (sys.seek(fd, 0, .end)) |end| {
        if (end == 0) core.die(1, "{f}: cannot determine file size", .{core.qf(in_name)});
        _ = sys.seek(fd, 0, .set) catch |e| inputFailed(e);
        return .{ .fd = fd, .start = 0, .size = end };
    } else |_| {};
    if (in_stat.isDir()) core.dieErr(1, error.EISDIR, "{f}: cannot determine file size", .{core.qf(in_name)});
    const t = text.tempFile() catch |e| core.dieErr(1, e, "cannot create temporary file", .{});
    var size: u64 = 0;
    while (true) {
        const data = readIn(fd);
        if (data.len == 0) break;
        sys.writeAll(t, data) catch |e| core.dieErr(1, e, "temporary file", .{});
        size += data.len;
    }
    _ = sys.seek(t, 0, .set) catch |e| core.dieErr(1, e, "temporary file", .{});
    return .{ .fd = t, .start = 0, .size = size };
}

fn chunkBytes(fd: sys.fd_t, c: Chunks) void {
    var s: Series = .{};
    var at: u64 = 0;
    while (true) {
        var data = readIn(fd);
        if (data.len == 0) break;
        while (data.len > 0) {
            if (s.made == 0 or (at == c.end(s.made) and s.made < c.n)) s.start();
            // The last file also takes what was added to the input meanwhile.
            const left = if (s.made == c.n) data.len else c.end(s.made) - at;
            const k: usize = @intCast(@min(left, data.len));
            s.now.write(data[0..k]);
            data = data[k..];
            at += k;
        }
    }
    s.finish(c.n);
}

/// A line belongs to the chunk its first byte is in, so a long line can leave
/// the chunks after it empty.
fn chunkLines(fd: sys.fd_t, c: Chunks) void {
    var s: Series = .{};
    var at: u64 = 0;
    var k: u64 = 1; // the chunk being filled
    var fresh = true; // nothing written to it yet
    while (true) {
        var data = readIn(fd);
        if (data.len == 0) break;
        while (data.len > 0) {
            if (fresh) {
                // Skip chunks that ended inside the line before.
                while (k < c.n and c.end(k) <= at) : (k += 1) if (!elide) s.start();
                s.start();
                fresh = false;
            }
            // This chunk goes on to the first line end at or after its last byte.
            const look = if (k == c.n) data.len else (c.end(k) - 1) -| at;
            const nl = if (look < data.len) std.mem.indexOfScalarPos(u8, data, @intCast(look), eol) else null;
            const len = if (nl) |i| i + 1 else data.len;
            s.now.write(data[0..len]);
            data = data[len..];
            at += len;
            if (nl != null and k < c.n) {
                k += 1;
                fresh = true;
            }
        }
    }
    s.finish(c.n);
}

fn seekIn(in: Sized, at: u64) void {
    _ = sys.seek(in.fd, @intCast(in.start + at), .set) catch |e| inputFailed(e);
}

fn show(data: []const u8) void {
    core.out.write(data);
    if (core.out.failed()) core.exit(1);
}

fn oneChunkBytes(in: Sized, c: Chunks, k: u64) void {
    const start = c.end(k - 1);
    seekIn(in, start);
    var left = if (k == c.n) max else c.end(k) - start;
    while (left > 0) {
        const data = readIn(in.fd);
        if (data.len == 0) return;
        const n: usize = @intCast(@min(left, data.len));
        show(data[0..n]);
        left -= n;
    }
}

fn oneChunkLines(in: Sized, c: Chunks, k: u64) void {
    var at: u64 = 0;
    var inside = k == 1;
    if (k > 1) {
        // Start with the line after the one that has the last byte of the chunk before.
        at = c.end(k - 1) -| 1;
        seekIn(in, at);
        if (c.size == 0) inside = true;
    }
    const last = if (k == c.n) max else c.end(k);
    while (true) {
        var data = readIn(in.fd);
        if (data.len == 0) return;
        if (!inside) {
            const i = std.mem.indexOfScalar(u8, data, eol) orelse {
                at += data.len;
                continue;
            };
            inside = true;
            at += i + 1;
            data = data[i + 1 ..];
        }
        if (at >= last) return;
        const look = last - 1 - at;
        const nl = if (look < data.len) std.mem.indexOfScalarPos(u8, data, @intCast(look), eol) else null;
        show(data[0..if (nl) |i| i + 1 else data.len]);
        if (nl != null) return;
        at += data.len;
        // A line that has passed the end is still finished.
        if (at >= last) return finishLine(in.fd);
    }
}

fn finishLine(fd: sys.fd_t) void {
    while (true) {
        const data = readIn(fd);
        if (data.len == 0) return;
        const nl = std.mem.indexOfScalar(u8, data, eol);
        show(data[0..if (nl) |i| i + 1 else data.len]);
        if (nl != null) return;
    }
}

// ── Lines dealt out in turn ─────────────────────────────────────────────────

/// One of many files written at the same time. Its descriptor may be closed for
/// a while when the system allows no more of them.
const Hand = struct {
    piece: Piece = .{},
    made: bool = false,
    pending: std.ArrayListUnmanaged(u8) = .empty,

    const enough = 16384;
};

const Deal = struct {
    hands: []Hand,
    /// Next file to close when descriptors run out.
    victim: usize = 0,

    fn open(d: *Deal, h: *Hand) void {
        if (h.piece.fd != null) return;
        while (true) {
            const r = if (h.made)
                sys.open(h.piece.name, .{ .mode = .w, .append = true })
            else if (openPiece(h.piece.name)) |f| {
                h.piece = f;
                h.made = true;
                return;
            } else |e| @as(sys.Error!sys.fd_t, e);
            if (r) |fd| {
                h.piece.fd = fd;
                return;
            } else |e| {
                if ((e != error.EMFILE and e != error.ENFILE) or filter != null or !d.closeOne())
                    core.dieErr(1, e, "{f}", .{core.qf(h.piece.name)});
            }
        }
    }

    fn closeOne(d: *Deal) bool {
        for (0..d.hands.len) |_| {
            const h = &d.hands[d.victim];
            d.victim = (d.victim + 1) % d.hands.len;
            if (h.piece.fd != null) {
                h.piece.close();
                return true;
            }
        }
        return false;
    }

    fn send(d: *Deal, h: *Hand) void {
        if (h.pending.items.len == 0) return;
        d.open(h);
        h.piece.write(h.pending.items);
        h.pending.clearRetainingCapacity();
    }

    fn add(d: *Deal, h: *Hand, data: []const u8) void {
        if (h.piece.deaf) return;
        if (h.pending.items.len + data.len > Hand.enough) {
            d.send(h);
            if (data.len > Hand.enough) {
                d.open(h);
                return h.piece.write(data);
            }
        }
        h.pending.appendSlice(core.arena, data) catch core.oom();
        if (unbuffered) d.send(h);
    }

    fn allDeaf(d: *const Deal) bool {
        for (d.hands) |h| if (!h.piece.deaf) return false;
        return true;
    }
};

fn robin(fd: sys.fd_t, n: u64) void {
    if (n > 1 << 32) core.oom();
    var d: Deal = .{ .hands = core.alloc(Hand, @intCast(n)) };
    for (d.hands) |*h| h.* = .{ .piece = .{ .name = names.next() } };
    var i: usize = 0;
    while (true) {
        var data = readIn(fd);
        if (data.len == 0) break;
        while (data.len > 0) {
            const nl = std.mem.indexOfScalar(u8, data, eol);
            const len = if (nl) |k| k + 1 else data.len;
            d.add(&d.hands[i], data[0..len]);
            data = data[len..];
            if (nl != null) i = (i + 1) % d.hands.len;
        }
        if (filter != null and d.allDeaf()) break;
    }
    for (d.hands) |*h| {
        d.send(h);
        if (!h.made and !elide) d.open(h);
        h.piece.close();
    }
}

fn oneRobin(fd: sys.fd_t, k: u64, n: u64) void {
    var i: u64 = 1;
    while (true) {
        if (core.out.failed()) return;
        var data = readIn(fd);
        if (data.len == 0) return;
        while (data.len > 0) {
            const nl = std.mem.indexOfScalar(u8, data, eol);
            const len = if (nl) |x| x + 1 else data.len;
            if (i == k) {
                show(data[0..len]);
                if (unbuffered) core.out.flush();
            }
            data = data[len..];
            if (nl != null) i = if (i == n) 1 else i + 1;
        }
    }
}
