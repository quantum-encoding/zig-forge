//! zjoin - join lines of two sorted files on a common field, as GNU join does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const text = core.text;

pub const std_options = core.std_options;

const help =
    \\Usage: zjoin [OPTION]... FILE1 FILE2
    \\For each pair of input lines with identical join fields, write a line to
    \\standard output. The default join field is the first, delimited by blanks.
    \\
    \\When FILE1 or FILE2 (not both) is -, read standard input.
    \\
    \\  -a FILENUM             also print unpairable lines from file FILENUM, where
    \\                           FILENUM is 1 or 2, corresponding to FILE1 or FILE2
    \\  -e STRING              replace missing (empty) input fields with STRING
    \\  -i, --ignore-case      ignore differences in case when comparing fields
    \\  -j FIELD               equivalent to '-1 FIELD -2 FIELD'
    \\  -o FORMAT              obey FORMAT while constructing output line
    \\  -t CHAR                use CHAR as input and output field separator
    \\  -v FILENUM             like -a FILENUM, but suppress joined output lines
    \\  -1 FIELD               join on this FIELD of file 1
    \\  -2 FIELD               join on this FIELD of file 2
    \\      --check-order      check that the input is correctly sorted, even if all
    \\                           input lines are pairable
    \\      --nocheck-order    do not check that the input is correctly sorted
    \\      --header           treat the first line in each file as field headers,
    \\                           print them without trying to pair them
    \\  -z, --zero-terminated  lines end with NUL, not newline
    \\      --help             display this help and exit
    \\      --version          output version information and exit
    \\
    \\Unless -t CHAR is given, leading blanks separate fields and are ignored, else
    \\fields are separated by CHAR. Any FIELD is a field number counted from 1.
    \\FORMAT is one or more comma or blank separated specifications, each being
    \\'FILENUM.FIELD' or '0', the join field; or 'auto', where the first line of each
    \\file determines the number of fields output for each line.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zjoin", help, run);
}

const O = enum { also, empty, ignore_case, field, format, tab, only, field1, field2, check, nocheck, header, zero, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .also, .s = 'a', .arg = .required },
    .{ .id = .empty, .s = 'e', .arg = .required },
    .{ .id = .ignore_case, .s = 'i', .l = "ignore-case" },
    .{ .id = .field, .s = 'j', .arg = .required },
    .{ .id = .format, .s = 'o', .arg = .required },
    .{ .id = .tab, .s = 't', .arg = .required },
    .{ .id = .only, .s = 'v', .arg = .required },
    .{ .id = .field1, .s = '1', .arg = .required },
    .{ .id = .field2, .s = '2', .arg = .required },
    .{ .id = .check, .l = "check-order" },
    .{ .id = .nocheck, .l = "nocheck-order" },
    .{ .id = .header, .l = "header" },
    .{ .id = .zero, .s = 'z', .l = "zero-terminated" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const Separator = union(enum) {
    blanks,
    /// The whole line is one field.
    none,
    char: []const u8,
};

const Check = enum { late, always, never };

/// One output column: field `field` of file 1 or 2, or the join field for file 0.
const Column = struct { file: u2, field: usize = 0 };

var separator: Separator = .blanks;
var between: []const u8 = " ";
var eol: u8 = '\n';
var fold = false;
var filler: ?[]const u8 = null;
var key: [2]?usize = .{ null, null };
var columns: std.ArrayListUnmanaged(Column) = .empty;
var auto = false;
var check: Check = .late;
/// Lines without a partner have been seen, so wrong order would matter.
var unpaired = false;

/// What an operand after an option in an old form may belong to.
const Owner = enum { nothing, format, field1, field2 };
const Operand = struct { s: []const u8, owner: Owner };

fn run(args: []const []const u8) u8 {
    var also = [2]bool{ false, false };
    var pairs = true;
    var header = false;
    var tab_given = false;
    var names: std.ArrayListUnmanaged(Operand) = .empty;
    var old = [2]usize{ 0, 0 };
    var owner: Owner = .nothing;
    var p: P = .init(args, &options);
    while (true) {
        const o = p.next();
        // Operands met since the last option.
        for (p.operands.items) |s| {
            addName(&names, .{ .s = s, .owner = owner }, &old);
            if (owner != .format) owner = .nothing;
        }
        p.operands.clearRetainingCapacity();
        owner = .nothing;
        const v = (o orelse break).value orelse "";
        switch (o.?.id) {
            .also, .only => {
                if (o.?.id == .only) pairs = false;
                switch (text.number(v)) {
                    .value => |n| if (n == 1 or n == 2) {
                        also[@intCast(n - 1)] = true;
                        continue;
                    },
                    else => {},
                }
                core.die(1, "invalid file number: {f}", .{core.q(v)});
            },
            .empty => {
                if (filler) |f| if (!std.mem.eql(u8, f, v)) core.die(1, "conflicting empty-field replacement strings", .{});
                filler = v;
            },
            .ignore_case => fold = true,
            .field => {
                // "-j1 N" is an old way to write "-1 N".
                const joined = v.ptr != args[p.i - 1].ptr;
                if (joined and (std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "2"))) {
                    const second = v[0] == '2';
                    old[@intFromBool(second)] += 1;
                    owner = if (second) .field2 else .field1;
                } else {
                    const f = fieldNumber(v);
                    setKey(0, f);
                    setKey(1, f);
                }
            },
            .format => if (std.mem.eql(u8, v, "auto")) {
                auto = true;
            } else {
                addColumns(v);
                owner = .format;
            },
            .tab => {
                const t = parseTab(v);
                if (tab_given and !std.meta.eql(std.meta.activeTag(t), std.meta.activeTag(separator)) or
                    (tab_given and t == .char and !std.mem.eql(u8, t.char, separator.char))) core.die(1, "incompatible tabs", .{});
                separator = t;
                tab_given = true;
                between = switch (t) {
                    .char => |c| c,
                    else => "\n",
                };
            },
            .field1 => setKey(0, fieldNumber(v)),
            .field2 => setKey(1, fieldNumber(v)),
            .check => check = .always,
            .nocheck => check = .never,
            .header => header = true,
            .zero => eol = 0,
            .help => core.help(),
            .version => core.version(),
        }
    }
    if (names.items.len == 0) core.usageErr(1, "missing operand", .{});
    if (names.items.len == 1) core.usageErr(1, "missing operand after {f}", .{core.q(args[args.len - 1])});
    // "-j1" that turned out to have no number after it means "-j 1".
    for (old, 0..) |n, f| if (n > 0) {
        setKey(0, f);
        setKey(1, f);
    };

    var files: [2]File = undefined;
    const both = std.mem.eql(u8, names.items[0].s, "-") and std.mem.eql(u8, names.items[1].s, "-");
    for (&files, names.items, 0..) |*f, n, i| {
        const fd = if (std.mem.eql(u8, n.s, "-")) 0 else sys.open(n.s, .{}) catch |e| core.dieErr(1, e, "{f}", .{core.qf(n.s)});
        f.* = .{ .name = n.s, .key = key[i] orelse 0, .also = also[i], .lines = undefined };
        f.lines = .init(fd, eol);
    }
    if (both) core.die(1, "both files cannot be standard input", .{});
    join(&files[0], &files[1], pairs, header);
    if (files[0].told or files[1].told) core.die(1, "input is not in sorted order", .{});
    return 0;
}

/// Take an operand. A third one means that one before it belongs to -o or -j.
fn addName(names: *std.ArrayListUnmanaged(Operand), x: Operand, old: *[2]usize) void {
    if (names.items.len == 2) {
        const i: usize = if (names.items[0].owner != .nothing) 0 else 1;
        const o = names.orderedRemove(i);
        switch (o.owner) {
            .nothing => core.usageErr(1, "extra operand {f}", .{core.q(x.s)}),
            .format => addColumns(o.s),
            .field1 => {
                old[0] -= 1;
                setKey(0, fieldNumber(o.s));
            },
            .field2 => {
                old[1] -= 1;
                setKey(1, fieldNumber(o.s));
            },
        }
    }
    names.append(core.arena, x) catch core.oom();
}

fn parseTab(v: []const u8) Separator {
    if (v.len == 0 or std.mem.eql(u8, v, "\n")) return .none;
    if (std.mem.eql(u8, v, "\\0")) return .{ .char = "\x00" };
    if (text.charLen(v) != v.len) core.die(1, "multi-character tab {f}", .{core.q(v)});
    return .{ .char = v };
}

fn setKey(file: usize, f: usize) void {
    if (key[file]) |k| if (k != f) core.die(1, "incompatible join fields {d}, {d}", .{ k, f });
    key[file] = f;
}

/// A field number, given back counted from 0.
fn fieldNumber(v: []const u8) usize {
    switch (text.number(v)) {
        .value => |n| if (n > 0) return @intCast(n - 1),
        .huge => return std.math.maxInt(usize),
        .invalid => {},
    }
    core.die(1, "invalid field number: {f}", .{core.q(v)});
}

fn addColumns(list: []const u8) void {
    var it = std.mem.splitAny(u8, list, ", \t");
    while (it.next()) |s| {
        // A separator may end the list.
        if (s.len == 0 and it.peek() == null and list.len > 0) return;
        const c: Column = if (s.len == 0) badColumn(s) else switch (s[0]) {
            '0' => if (s.len == 1) .{ .file = 0 } else badField(s),
            '1', '2' => if (s.len > 1 and s[1] == '.') .{ .file = @intCast(s[0] - '0'), .field = fieldNumber(s[2..]) } else badField(s),
            else => badColumn(s),
        };
        columns.append(core.arena, c) catch core.oom();
    }
}

fn badColumn(s: []const u8) noreturn {
    core.die(1, "invalid file number in field spec: {f}", .{core.q(s)});
}

fn badField(s: []const u8) noreturn {
    core.die(1, "invalid field specifier: {f}", .{core.q(s)});
}

// ── Input ───────────────────────────────────────────────────────────────────

/// A line of its own memory, which is used again.
const Line = struct {
    data: std.ArrayListUnmanaged(u8) = .empty,
    fields: std.ArrayListUnmanaged([2]usize) = .empty,

    fn set(l: *Line, s: []const u8) void {
        l.data.clearRetainingCapacity();
        l.data.appendSlice(core.arena, s) catch core.oom();
        l.fields.clearRetainingCapacity();
        switch (separator) {
            .none => l.add(0, s.len),
            .char => |c| {
                if (s.len == 0) return;
                var at: usize = 0;
                while (std.mem.indexOfPos(u8, s, at, c)) |i| {
                    l.add(at, i);
                    at = i + c.len;
                }
                l.add(at, s.len);
            },
            .blanks => {
                var i: usize = 0;
                while (true) {
                    while (i < s.len) i += blank(s[i..]) orelse break;
                    if (i == s.len) return;
                    const from = i;
                    while (i < s.len and blank(s[i..]) == null) i += text.charLen(s[i..]);
                    l.add(from, i);
                }
            },
        }
    }

    inline fn blank(s: []const u8) ?usize {
        if (s[0] == '\n') return 1;
        const n = text.blankLen(s);
        return if (n == 0) null else n;
    }

    fn add(l: *Line, a: usize, b: usize) void {
        l.fields.append(core.arena, .{ a, b }) catch core.oom();
    }

    fn field(l: *const Line, n: usize) ?[]const u8 {
        if (n >= l.fields.items.len) return null;
        const f = l.fields.items[n];
        return l.data.items[f[0]..f[1]];
    }
};

const File = struct {
    name: []const u8,
    key: usize,
    /// Print lines without a partner.
    also: bool,
    lines: core.input.Lines,
    /// Lines at hand: first those with the same key, then maybe one more.
    held: std.ArrayListUnmanaged(*Line) = .empty,
    n: usize = 0,
    count: u64 = 0,
    told: bool = false,
    /// Fields that `-o auto` prints, from the first line.
    width: usize = 0,

    /// Read a line after those at hand.
    fn read(f: *File) bool {
        const l = (f.lines.next() catch |e| core.dieErr(1, e, "read error", .{})) orelse return false;
        f.count += 1;
        if (f.n == f.held.items.len) {
            const new = &core.alloc(Line, 1)[0];
            new.* = .{};
            f.held.append(core.arena, new) catch core.oom();
        }
        const line = f.held.items[f.n];
        line.set(l.text);
        if (f.n > 0) f.checkOrder(f.held.items[f.n - 1], line);
        f.n += 1;
        return true;
    }

    fn first(f: *const File) ?*const Line {
        return if (f.n > 0) f.held.items[0] else null;
    }

    /// Let go of the first `k` lines. The memory of one stays ready for the next.
    fn drop(f: *File, k: usize) void {
        if (k < f.n) std.mem.swap(*Line, &f.held.items[0], &f.held.items[k]);
        f.n -= k;
    }

    /// Go on to the next line, which is compared with the one before it.
    fn step(f: *File) void {
        if (!f.read()) return f.drop(1);
        f.drop(1);
    }

    fn checkOrder(f: *File, a: *const Line, b: *const Line) void {
        if (f.told or !(check == .always or (check == .late and unpaired))) return;
        if (compare(a.field(f.key), b.field(f.key)) != .gt) return;
        core.warn("{s}:{d}: is not sorted: {s}", .{ f.name, f.count, b.data.items });
        if (check == .always) core.exit(1);
        f.told = true;
    }
};

fn compare(a: ?[]const u8, b: ?[]const u8) std.math.Order {
    const x = a orelse return if (b == null) .eq else .lt;
    const y = b orelse return .gt;
    // An empty field and a missing one sort alike.
    if (!fold) return sys.collate(x, y);
    const n = @min(x.len, y.len);
    for (x[0..n], y[0..n]) |c, d| {
        const o = std.math.order(std.ascii.toUpper(c), std.ascii.toUpper(d));
        if (o != .eq) return o;
    }
    return std.math.order(x.len, y.len);
}

// ── Joining ─────────────────────────────────────────────────────────────────

fn join(a: *File, b: *File, pairs: bool, header: bool) void {
    _ = a.read();
    _ = b.read();
    if (a.first()) |l| a.width = l.fields.items.len;
    if (b.first()) |l| b.width = l.fields.items.len;
    if (header and (a.n > 0 or b.n > 0)) {
        write(a, b, a.first(), b.first());
        // Headers have no place in the order.
        for ([_]*File{ a, b }) |f| if (f.n > 0) {
            f.n = 0;
            _ = f.read();
        };
    }
    while (a.first()) |x| {
        const y = b.first() orelse break;
        if (core.out.failed()) return;
        const order = compare(x.field(a.key), y.field(b.key));
        if (order != .eq) {
            const f = if (order == .lt) a else b;
            if (f.also) if (order == .lt) write(a, b, x, null) else write(a, b, null, y);
            // The next line is read before this one counts as without a partner.
            f.step();
            unpaired = true;
            continue;
        }
        const n = group(a);
        const m = group(b);
        if (pairs) for (a.held.items[0..n]) |l| for (b.held.items[0..m]) |k| {
            if (core.out.failed()) return;
            write(a, b, l, k);
        };
        a.drop(n);
        b.drop(m);
    }
    // One file has ended. The rest of the other is read to print it, and to check
    // its order until something is found wrong.
    const other = a.n > 0 and b.n > 0;
    for ([_]*File{ a, b }) |f| {
        if (f.n == 0 or !(f.also or (check != .never and !(a.told and b.told)))) continue;
        if (other or (if (f == a) b.count else a.count) > 0) unpaired = true;
        while (f.first()) |l| {
            if (core.out.failed()) return;
            if (f.also) if (f == a) write(a, b, l, null) else write(a, b, null, l);
            if (f.told and !f.also) break;
            f.step();
        }
    }
}

/// Read all lines with the key of the first one and return how many there are.
fn group(f: *File) usize {
    var n: usize = 1;
    while (true) : (n += 1) {
        if (n == f.n and !f.read()) return n;
        if (compare(f.held.items[0].field(f.key), f.held.items[n].field(f.key)) != .eq) return n;
    }
}

fn write(a: *const File, b: *const File, x: ?*const Line, y: ?*const Line) void {
    const out = core.out;
    if (columns.items.len > 0) {
        for (columns.items, 0..) |c, i| {
            if (i > 0) out.write(between);
            switch (c.file) {
                0 => if (x) |l| put(l, a.key) else put(y, b.key),
                1 => put(x, c.field),
                else => put(y, c.field),
            }
        }
    } else {
        if (x) |l| put(l, a.key) else put(y, b.key);
        rest(a, x);
        rest(b, y);
    }
    out.byte(eol);
}

/// All fields but the join field.
fn rest(f: *const File, line: ?*const Line) void {
    const n = if (auto) f.width else if (line) |l| l.fields.items.len else 0;
    for (0..n) |i| if (i != f.key) {
        core.out.write(between);
        put(line, i);
    };
}

fn put(line: ?*const Line, n: usize) void {
    const s = if (line) |l| l.field(n) orelse "" else "";
    core.out.write(if (s.len > 0) s else filler orelse "");
}
