//! zcomm - compare two sorted files line by line, as GNU comm does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zcomm [OPTION]... FILE1 FILE2
    \\Compare sorted files FILE1 and FILE2 line by line.
    \\
    \\When FILE1 or FILE2 (not both) is -, read standard input.
    \\
    \\With no options, produce three-column output. Column one contains lines unique
    \\to FILE1, column two contains lines unique to FILE2, and column three contains
    \\lines common to both files.
    \\
    \\  -1                      suppress column 1 (lines unique to FILE1)
    \\  -2                      suppress column 2 (lines unique to FILE2)
    \\  -3                      suppress column 3 (lines that appear in both files)
    \\      --check-order       check that the input is correctly sorted, even if
    \\                            all input lines are pairable
    \\      --nocheck-order     do not check that the input is correctly sorted
    \\      --output-delimiter=STR  separate columns with STR
    \\      --total             output a summary
    \\  -z, --zero-terminated   lines end with NUL, not newline
    \\      --help              display this help and exit
    \\      --version           output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zcomm", help, run);
}

const O = enum { one, two, three, check, nocheck, delimiter, total, zero, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .one, .s = '1' },
    .{ .id = .two, .s = '2' },
    .{ .id = .three, .s = '3' },
    .{ .id = .check, .l = "check-order" },
    .{ .id = .nocheck, .l = "nocheck-order" },
    .{ .id = .delimiter, .l = "output-delimiter", .arg = .required },
    .{ .id = .total, .l = "total" },
    .{ .id = .zero, .s = 'z', .l = "zero-terminated" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const Check = enum {
    /// Only once the files are known to differ.
    late,
    always,
    never,
};

var check: Check = .late;
var differ = false;

const File = struct {
    name: []const u8,
    number: u8,
    lines: core.input.Lines,
    now: ?[]const u8 = null,
    /// Copies of the last two lines, the newer one at `turn`.
    kept: [2][]u8 = .{ &.{}, &.{} },
    length: [2]usize = .{ 0, 0 },
    held: usize = 0,
    turn: u1 = 0,
    told: bool = false,

    fn step(f: *File) void {
        const l = f.lines.next() catch |e| core.dieErr(1, e, "{f}", .{core.qf(f.name)});
        if (check == .never) {
            f.now = if (l) |x| x.text else null;
            return;
        }
        if (l) |x| {
            f.turn +%= 1;
            const k = &f.kept[f.turn];
            if (k.len < x.text.len) k.* = core.alloc(u8, @max(256, x.text.len * 2));
            @memcpy(k.*[0..x.text.len], x.text);
            f.length[f.turn] = x.text.len;
            f.held = @min(f.held + 1, 2);
            f.now = k.*[0..x.text.len];
        } else f.now = null;
        // At the end the last pair is looked at again, since the files may have
        // turned out to differ after it was read.
        if (f.held == 2) f.checkOrder();
    }

    fn checkOrder(f: *File) void {
        if (f.told or !(check == .always or differ)) return;
        const older = f.turn +% 1;
        if (sys.collate(f.kept[older][0..f.length[older]], f.kept[f.turn][0..f.length[f.turn]]) != .gt) return;
        core.warn("file {d} is not in sorted order", .{f.number});
        if (check == .always) core.exit(1);
        f.told = true;
    }
};

fn run(args: []const []const u8) u8 {
    var show = [3]bool{ true, true, true };
    var delim: ?[]const u8 = null;
    var total = false;
    var eol: u8 = '\n';
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .one => show[0] = false,
        .two => show[1] = false,
        .three => show[2] = false,
        .check => check = .always,
        .nocheck => check = .never,
        .delimiter => {
            const v: []const u8 = if (o.value.?.len > 0) o.value.? else "\x00";
            if (delim) |d| if (!std.mem.eql(u8, d, v)) core.die(1, "multiple output delimiters specified", .{});
            delim = v;
        },
        .total => total = true,
        .zero => eol = 0,
        .help => core.help(),
        .version => core.version(),
    };
    const names = p.operands.items;
    if (names.len == 0) core.usageErr(1, "missing operand", .{});
    if (names.len == 1) core.usageErr(1, "missing operand after {f}", .{core.q(args[args.len - 1])});
    if (names.len > 2) core.usageErr(1, "extra operand {f}", .{core.q(names[2])});

    const out = core.out;
    const sep = delim orelse "\t";
    var files: [2]File = undefined;
    for (&files, names, 1..) |*f, name, i| {
        const fd = if (std.mem.eql(u8, name, "-")) 0 else sys.open(name, .{}) catch |e| core.dieErr(1, e, "{f}", .{core.qf(name)});
        f.* = .{ .name = name, .number = @intCast(i), .lines = .init(fd, eol) };
        f.step();
    }
    var counts: [3]u64 = @splat(0);
    while (!out.failed()) {
        const a = files[0].now;
        const b = files[1].now;
        const order: std.math.Order = if (a == null) (if (b == null) break else .gt) else if (b == null) .lt else sys.collate(a.?, b.?);
        const column: usize = switch (order) {
            .lt => 0,
            .gt => 1,
            .eq => 2,
        };
        counts[column] += 1;
        if (order != .eq) differ = true;
        if (show[column]) {
            if (column >= 1 and show[0]) out.write(sep);
            if (column == 2 and show[1]) out.write(sep);
            out.write(if (order == .lt) a.? else b.?);
            out.byte(eol);
        }
        if (order != .gt) files[0].step();
        if (order != .lt) files[1].step();
    }
    if (total) {
        for (counts) |n| {
            out.print("{d}", .{n});
            out.write(sep);
        }
        out.write("total");
        out.byte(eol);
    }
    if (files[0].told or files[1].told) core.die(1, "input is not in sorted order", .{});
    return 0;
}
