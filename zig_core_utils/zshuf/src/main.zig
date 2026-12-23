//! zshuf - put lines in random order, as GNU shuf does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const text = core.text;

pub const std_options = core.std_options;

const help =
    \\Usage: zshuf [OPTION]... [FILE]
    \\  or:  zshuf -e [OPTION]... [ARG]...
    \\  or:  zshuf -i LO-HI [OPTION]...
    \\Write a random permutation of the input lines to standard output.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\  -e, --echo                treat each ARG as an input line
    \\  -i, --input-range=LO-HI   treat each number LO through HI as an input line
    \\  -n, --head-count=COUNT    output at most COUNT lines
    \\  -o, --output=FILE         write result to FILE instead of standard output
    \\      --random-source=FILE  get random bytes from FILE
    \\  -r, --repeat              output lines can be repeated
    \\  -z, --zero-terminated     lines end with NUL, not newline
    \\      --help                display this help and exit
    \\      --version             output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zshuf", help, run);
}

const O = enum { echo, range, count, output, source, repeat, zero, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .echo, .s = 'e', .l = "echo" },
    .{ .id = .range, .s = 'i', .l = "input-range", .arg = .required },
    .{ .id = .count, .s = 'n', .l = "head-count", .arg = .required },
    .{ .id = .output, .s = 'o', .l = "output", .arg = .required },
    .{ .id = .source, .l = "random-source", .arg = .required },
    .{ .id = .repeat, .s = 'r', .l = "repeat" },
    .{ .id = .zero, .s = 'z', .l = "zero-terminated" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const max = std.math.maxInt(u64);

/// The lines to choose from.
const Lines = union(enum) {
    list: []const []const u8,
    /// Consecutive numbers.
    from: u64,

    fn write(l: Lines, i: u64, eol: u8) void {
        switch (l) {
            .list => |x| core.out.write(x[@intCast(i)]),
            .from => |lo| {
                var b: [20]u8 = undefined;
                core.out.write(std.fmt.bufPrint(&b, "{d}", .{lo + i}) catch unreachable);
            },
        }
        core.out.byte(eol);
    }
};

fn run(args: []const []const u8) u8 {
    core.text.guardStandard();
    var echo = false;
    var range: ?struct { lo: u64, n: u64 } = null;
    var count: u64 = max;
    var output: ?[]const u8 = null;
    var source: ?[]const u8 = null;
    var repeat = false;
    var eol: u8 = '\n';
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .echo => echo = true,
        .range => {
            if (range != null) core.die(1, "multiple -i options specified", .{});
            const v = o.value.?;
            const dash = std.mem.indexOfScalar(u8, v, '-') orelse badRange(v);
            const lo = text.number(v[0..dash]);
            const hi = text.number(v[dash + 1 ..]);
            if (lo == .invalid or hi == .invalid) badRange(v);
            if (lo == .huge or hi == .huge) core.dieErr(1, error.EOVERFLOW, "invalid input range: {f}", .{core.q(v)});
            const n = hi.value -% lo.value +% 1;
            // Empty only when written as "3-2"; all 64-bit numbers are too many.
            if ((lo.value <= hi.value) == (n == 0)) badRange(v);
            range = .{ .lo = lo.value, .n = n };
        },
        .count => switch (text.number(o.value.?)) {
            .value => |n| count = @min(count, n),
            .huge => {},
            .invalid => core.die(1, "invalid line count: {f}", .{core.q(o.value.?)}),
        },
        .output => {
            if (output) |x| if (!std.mem.eql(u8, x, o.value.?)) core.die(1, "multiple output files specified", .{});
            output = o.value.?;
        },
        .source => {
            if (source) |x| if (!std.mem.eql(u8, x, o.value.?)) core.die(1, "multiple random sources specified", .{});
            source = o.value.?;
        },
        .repeat => repeat = true,
        .zero => eol = 0,
        .help => core.help(),
        .version => core.version(),
    };
    const operands = p.operands.items;
    if (echo and range != null) core.usageErr(1, "cannot combine -e and -i options", .{});
    const most: usize = if (echo) std.math.maxInt(usize) else if (range != null) 0 else 1;
    if (operands.len > most) core.usageErr(1, "extra operand {f}", .{core.q(operands[most])});

    var lines: Lines = .{ .list = &.{} };
    var n: u64 = 0;
    var random: Random = undefined;
    if (echo) {
        lines = .{ .list = operands };
        n = operands.len;
    } else if (range) |r| {
        lines = .{ .from = r.lo };
        n = r.n;
    }
    // A few lines of a large input are chosen while it is read, without keeping it.
    var sampled = false;
    if (!echo and range == null and count > 0) {
        const name = if (operands.len > 0) operands[0] else "-";
        const fd = if (std.mem.eql(u8, name, "-")) 0 else sys.open(name, .{}) catch |e| core.dieErr(1, e, "{f}", .{core.qf(name)});
        const st = sys.fstat(fd) catch |e| core.dieErr(1, e, "read error", .{});
        const large = !st.isReg() or st.size > 8 << 20;
        sampled = !repeat and count != max and large;
        if (sampled) random = .init(source);
        const list = (if (sampled) sample(fd, eol, count, &random) else all(fd, eol)) catch |e| core.dieErr(1, e, "read error", .{});
        lines = .{ .list = list };
        n = list.len;
    }
    if (!repeat) count = @min(count, n);
    if (!sampled) random = .init(source);

    // The output is opened last, so that it can be the input.
    if (output) |name| {
        const fd = sys.open(name, .{ .mode = .w, .create = true, .trunc = true }) catch |e| core.dieErr(1, e, "{f}", .{core.qf(name)});
        sys.dup2(fd, 1) catch |e| core.dieErr(1, e, "{f}", .{core.qf(name)});
        sys.close(fd);
    }
    if (repeat) {
        if (count == 0) return 0;
        if (n == 0) core.die(1, "no lines to repeat", .{});
        var i: u64 = 0;
        while (i < count and !core.out.failed()) : (i += 1) lines.write(random.below(n), eol);
        return 0;
    }
    permute(lines, n, count, &random, eol);
    return 0;
}

fn badRange(v: []const u8) noreturn {
    core.die(1, "invalid input range: {f}", .{core.q(v)});
}

/// Print `count` of `n` lines in random order, by swapping a random later line into
/// each place in turn.
fn permute(lines: Lines, n: u64, count: u64, random: *Random, eol: u8) void {
    const pages = std.heap.page_allocator;
    if (count >= n / 16) {
        const at = pages.alloc(u64, std.math.cast(usize, n) orelse core.oom()) catch core.oom();
        for (at, 0..) |*x, i| x.* = i;
        for (0..@intCast(count)) |i| {
            const j = i + random.below(n - i);
            std.mem.swap(u64, &at[i], &at[@intCast(j)]);
        }
        for (at[0..@intCast(count)]) |i| {
            if (core.out.failed()) return;
            lines.write(i, eol);
        }
        return;
    }
    // For a small part of many lines only the places that changed are kept.
    var moved: std.AutoHashMapUnmanaged(u64, u64) = .empty;
    const chosen = pages.alloc(u64, @intCast(count)) catch core.oom();
    for (chosen, 0..) |*c, i| {
        const j = i + random.below(n - i);
        const here = moved.get(i) orelse i;
        c.* = moved.get(j) orelse j;
        moved.put(pages, j, here) catch core.oom();
    }
    for (chosen) |i| lines.write(i, eol);
}

fn all(fd: sys.fd_t, eol: u8) sys.Error![]const []const u8 {
    const data = try core.input.readAll(fd);
    var n = text.count(data, eol);
    if (data.len > 0 and data[data.len - 1] != eol) n += 1;
    const list = core.alloc([]const u8, n);
    var at: usize = 0;
    for (list) |*l| {
        const end = std.mem.indexOfScalarPos(u8, data, at, eol) orelse data.len;
        l.* = data[at..end];
        at = end + 1;
    }
    return list;
}

/// Read everything but keep only `k` lines, each with the same chance.
fn sample(fd: sys.fd_t, eol: u8, k: u64, random: *Random) sys.Error![]const []const u8 {
    const Slot = std.ArrayListUnmanaged(u8);
    var slots: std.ArrayListUnmanaged(Slot) = .empty;
    var lines: core.input.Lines = .init(fd, eol);
    var seen: u64 = 0;
    while (true) {
        // The place is chosen before it is known whether there is another line.
        const at = if (seen < k) seen else random.below(seen + 1);
        const l = try lines.next() orelse break;
        seen += 1;
        if (at >= k) continue;
        if (at == slots.items.len) slots.append(core.arena, .empty) catch core.oom();
        const s = &slots.items[@intCast(at)];
        s.clearRetainingCapacity();
        s.appendSlice(core.arena, l.text) catch core.oom();
    }
    const list = core.alloc([]const u8, slots.items.len);
    for (list, slots.items) |*l, s| l.* = s.items;
    return list;
}

/// Random numbers, from a file or the system.
const Random = struct {
    name: ?[]const u8,
    fd: sys.fd_t = -1,
    buf: [4096]u8 = undefined,
    at: usize = 0,
    end: usize = 0,
    /// Randomness left over from numbers drawn before: `num` is one of 0..top.
    num: u64 = 0,
    top: u64 = 0,

    fn init(source: ?[]const u8) Random {
        var r: Random = .{ .name = source };
        if (source) |s| r.fd = sys.open(s, .{}) catch |e| core.dieErr(1, e, "{f}", .{core.qf(s)});
        return r;
    }

    fn byte(r: *Random) u8 {
        if (r.at == r.end) {
            r.at = 0;
            if (r.name) |n| {
                r.end = sys.read(r.fd, &r.buf) catch |e| core.dieErr(1, e, "{f}: read error", .{core.q(n)});
                if (r.end == 0) core.die(1, "{f}: end of file", .{core.q(n)});
            } else {
                sys.random(&r.buf) catch |e| core.dieErr(1, e, "cannot get random bytes", .{});
                r.end = r.buf.len;
            }
        }
        r.at += 1;
        return r.buf[r.at - 1];
    }

    /// A number below `n`, which is not 0, each with the same chance. Takes no more
    /// bytes than needed and in the order GNU does, so that a given source gives the
    /// same result.
    fn below(r: *Random, n: u64) u64 {
        const last = n - 1;
        while (true) {
            while (r.top < last) {
                r.num = r.num << 8 | r.byte();
                r.top = r.top << 8 | 0xff;
            }
            if (r.top == last) {
                const num = r.num;
                r.num = 0;
                r.top = 0;
                return num;
            }
            // Numbers above the last whole multiple of `n` would favour small results.
            const excess = r.top - last;
            const unusable = excess % n;
            const usable = r.top - unusable;
            if (r.num <= usable) {
                const num = r.num % n;
                r.num /= n;
                r.top = excess / n;
                return num;
            }
            r.num -= usable + 1;
            r.top = unusable - 1;
        }
    }
};
