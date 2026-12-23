//! ztruncate - shrink or extend files to a size, as GNU truncate does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: ztruncate OPTION... FILE...
    \\Shrink or extend the size of each FILE to the specified size
    \\
    \\A FILE argument that does not exist is created.
    \\
    \\If a FILE is larger than the specified size, the extra data is lost.
    \\If a FILE is shorter, it is extended and the sparse extended part (hole)
    \\reads as zero bytes.
    \\
    \\  -c, --no-create        do not create any files
    \\  -o, --io-blocks        treat SIZE as number of IO blocks instead of bytes
    \\  -r, --reference=RFILE  base size on RFILE
    \\  -s, --size=SIZE        set or adjust the file size by SIZE bytes
    \\      --help             display this help and exit
    \\      --version          output version information and exit
    \\
    \\The SIZE argument is an integer and optional unit (example: 10K is 10*1024).
    \\Units are K,M,G,T,P,E,Z,Y,R,Q (powers of 1024) or KB,MB,... (powers of 1000).
    \\Binary prefixes can be used, too: KiB=K, MiB=M, and so on.
    \\
    \\SIZE may also be prefixed by one of the following modifying characters:
    \\'+' extend by, '-' reduce by, '<' at most, '>' at least,
    \\'/' round down to multiple of, '%' round up to multiple of.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "ztruncate", help, run);
}

const How = enum { exact, by, at_most, at_least, down, up };
const Size = struct { how: How, n: i64 };

fn isSpace(c: u8) bool {
    return c == ' ' or (c >= '\t' and c <= '\r');
}

fn parseSize(arg: []const u8) Size {
    var s = arg;
    while (s.len > 0 and isSpace(s[0])) s = s[1..];
    var how: How = .exact;
    if (s.len > 0) switch (s[0]) {
        '<' => how = .at_most,
        '>' => how = .at_least,
        '/' => how = .down,
        '%' => how = .up,
        else => {},
    };
    if (how != .exact) s = s[1..];
    while (s.len > 0 and isSpace(s[0])) s = s[1..];
    var d = s;
    var minus = false;
    if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
        if (how != .exact) core.usageErr(1, "multiple relative modifiers specified", .{});
        how = .by;
        minus = s[0] == '-';
        d = s[1..];
        // A unit alone means one of it, but not after a sign.
        if (d.len == 0 or !std.ascii.isDigit(d[0])) core.die(1, "Invalid number: {f}", .{core.q(s)});
    }
    const v = core.size.parse(d, &.{}) catch |e| switch (e) {
        error.Overflow => core.dieErr(1, error.EOVERFLOW, "Invalid number: {f}", .{core.q(s)}),
        else => core.die(1, "Invalid number: {f}", .{core.q(s)}),
    };
    const n = std.math.cast(i64, if (minus) -@as(i128, v) else @as(i128, v)) orelse
        core.dieErr(1, error.EOVERFLOW, "Invalid number: {f}", .{core.q(s)});
    if (n == 0 and (how == .down or how == .up)) core.die(1, "division by zero", .{});
    return .{ .how = how, .n = n };
}

/// Size of an open file; of a device, where its end is.
fn sizeOf(fd: sys.fd_t, st: sys.Stat) sys.Error!i64 {
    if (st.isReg()) return @intCast(st.size);
    return @intCast(try sys.seek(fd, 0, .end));
}

fn run(args: []const []const u8) u8 {
    const O = enum { no_create, blocks, reference, size, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .no_create, .s = 'c', .l = "no-create" },
        .{ .id = .blocks, .s = 'o', .l = "io-blocks" },
        .{ .id = .reference, .s = 'r', .l = "reference", .arg = .required },
        .{ .id = .size, .s = 's', .l = "size", .arg = .required },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var create = true;
    var blocks = false;
    var reference: ?[]const u8 = null;
    var size: ?Size = null;
    while (p.next()) |x| switch (x.id) {
        .no_create => create = false,
        .blocks => blocks = true,
        .reference => reference = x.value,
        .size => size = parseSize(x.value.?),
        .help => core.help(),
        .version => core.version(),
    };
    if (reference == null and size == null)
        core.usageErr(1, "you must specify either {f} or {f}", .{ core.q("--size"), core.q("--reference") });
    if (reference != null and size != null and size.?.how == .exact)
        core.usageErr(1, "you must specify a relative {f} with {f}", .{ core.q("--size"), core.q("--reference") });
    if (blocks and size == null)
        core.usageErr(1, "{f} was specified but {f} was not", .{ core.q("--io-blocks"), core.q("--size") });
    if (p.operands.items.len == 0) core.usageErr(1, "missing file operand", .{});

    var base: ?i64 = null;
    if (reference) |r| {
        const st = sys.stat(r) catch |e| core.dieErr(1, e, "cannot stat {f}", .{core.qa(r)});
        base = if (st.isReg()) @intCast(st.size) else n: {
            const fd = sys.open(r, .{}) catch |e| core.dieErr(1, e, "cannot get the size of {f}", .{core.qa(r)});
            defer sys.close(fd);
            break :n sizeOf(fd, st) catch |e| core.dieErr(1, e, "cannot get the size of {f}", .{core.qa(r)});
        };
    }
    const want = size orelse Size{ .how = .exact, .n = base.? };
    var ok = true;
    for (p.operands.items) |f| {
        const fd = sys.open(f, .{ .mode = .w, .create = create, .nonblock = true }) catch |e| {
            if (!create and e == error.ENOENT) continue;
            core.fail(e, "cannot open {f} for writing", .{core.qa(f)});
            ok = false;
            continue;
        };
        if (!resize(fd, f, want, base, blocks)) ok = false;
        sys.closeChecked(fd) catch |e| {
            core.fail(e, "failed to close {f}", .{core.qa(f)});
            ok = false;
        };
    }
    return if (ok) 0 else 1;
}

fn resize(fd: sys.fd_t, name: []const u8, want: Size, base: ?i64, blocks: bool) bool {
    const file = core.qa(name);
    const st = sys.fstat(fd) catch |e| {
        core.fail(e, "cannot fstat {f}", .{file});
        return false;
    };
    var n = want.n;
    if (blocks) n = std.math.mul(i64, n, st.blksize) catch {
        core.warn("overflow in {d} * {d} byte blocks for file {f}", .{ n, st.blksize, file });
        return false;
    };
    if (want.how != .exact) {
        const old = base orelse sizeOf(fd, st) catch |e| {
            core.fail(e, "cannot get the size of {f}", .{file});
            return false;
        };
        n = switch (want.how) {
            .at_least => @max(old, n),
            .at_most => @min(old, n),
            .down => old - @rem(old, n),
            else => sum: {
                const by = if (want.how == .by) n else if (@rem(old, n) == 0) 0 else n - @rem(old, n);
                break :sum std.math.add(i64, old, by) catch {
                    core.warn("overflow extending size of file {f}", .{file});
                    return false;
                };
            },
            .exact => unreachable,
        };
    }
    n = @max(n, 0);
    sys.truncate(fd, @intCast(n)) catch |e| {
        core.fail(e, "failed to truncate {f} at {d} bytes", .{ file, n });
        return false;
    };
    return true;
}
