//! zcut - print selected parts of lines, as GNU cut does.

const std = @import("std");
const core = @import("core");
const text = core.text;

pub const std_options = core.std_options;

const help =
    \\Usage: zcut OPTION... [FILE]...
    \\Print selected parts of lines from each FILE to standard output.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\  -b, --bytes=LIST              select only these bytes
    \\  -c, --characters=LIST         select only these characters (single bytes)
    \\  -d, --delimiter=DELIM         fields are separated by DELIM, not TAB
    \\  -f, --fields=LIST             select only these fields; lines without a
    \\                                  delimiter are printed whole unless -s is given
    \\  -n                            (ignored)
    \\      --complement              select what LIST does not name
    \\  -s, --only-delimited          do not print lines without a delimiter
    \\      --output-delimiter=STRING separate output with STRING; the default is
    \\                                  the input delimiter
    \\  -z, --zero-terminated         lines end with NUL, not newline
    \\      --help                    display this help and exit
    \\      --version                 output version information and exit
    \\
    \\Give exactly one of -b, -c and -f. LIST is one range or several separated by
    \\commas. Selected input is written once, in the order it is read. A range is
    \\N, N- (to the end of the line), N-M or -M (from the start), counted from 1.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zcut", help, run);
}

const O = enum { bytes, characters, delimiter, fields, n, complement, only, output, zero, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .bytes, .s = 'b', .l = "bytes", .arg = .required },
    .{ .id = .characters, .s = 'c', .l = "characters", .arg = .required },
    .{ .id = .delimiter, .s = 'd', .l = "delimiter", .arg = .required },
    .{ .id = .fields, .s = 'f', .l = "fields", .arg = .required },
    .{ .id = .n, .s = 'n' },
    .{ .id = .complement, .l = "complement" },
    .{ .id = .only, .s = 's', .l = "only-delimited" },
    .{ .id = .output, .l = "output-delimiter", .arg = .required },
    .{ .id = .zero, .s = 'z', .l = "zero-terminated" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const Range = struct { lo: u64, hi: u64 };
const end_of_line = std.math.maxInt(u64);

/// Selected positions, ascending and without overlap.
var ranges: []const Range = &.{};
var eol: u8 = '\n';
var delim: u8 = '\t';
var only_delimited = false;
var separator: ?[]const u8 = null;

var buf: [131072]u8 = undefined;

fn run(args: []const []const u8) u8 {
    var list: ?[]const u8 = null;
    var by_field = false;
    var complement = false;
    var delim_given = false;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .bytes, .characters, .fields => {
            if (list != null) core.usageErr(1, "only one list may be specified", .{});
            list = o.value.?;
            by_field = o.id == .fields;
        },
        .delimiter => {
            const d = o.value.?;
            if (d.len > 1) core.usageErr(1, "the delimiter must be a single character", .{});
            delim = if (d.len == 1) d[0] else 0;
            delim_given = true;
        },
        .n => {},
        .complement => complement = true,
        .only => only_delimited = true,
        .output => separator = if (o.value.?.len > 0) o.value.? else "\x00",
        .zero => eol = 0,
        .help => core.help(),
        .version => core.version(),
    };
    const l = list orelse core.usageErr(1, "you must specify a list of bytes, characters, or fields", .{});
    if (!by_field) {
        if (delim_given) core.usageErr(1, "an input delimiter may be specified only when operating on fields", .{});
        if (only_delimited) core.usageErr(1, "suppressing non-delimited lines makes sense\n\tonly when operating on fields", .{});
    }
    ranges = parseList(l, by_field, complement);
    if (by_field and separator == null) separator = core.dupe(&.{delim});

    var status: u8 = 0;
    for (text.files(p.operands.items)) |f| {
        const fd = text.open(f) orelse {
            status = 1;
            continue;
        };
        defer text.close(fd);
        (if (by_field) fields(fd) else bytes(fd)) catch |e| {
            core.fail(e, "{f}", .{core.qf(f)});
            status = 1;
        };
        if (core.out.failed()) break;
    }
    return status;
}

fn parseList(l: []const u8, by_field: bool, complement: bool) []const Range {
    var r: std.ArrayListUnmanaged(Range) = .empty;
    var i: usize = 0;
    while (true) {
        // One range: up to two numbers around a dash.
        var n: [2]?u64 = .{ null, null };
        var dash = false;
        while (i < l.len and l[i] != ',' and l[i] != ' ' and l[i] != '\t') {
            const c = l[i];
            if (c == '-') {
                if (dash) core.usageErr(1, "{s}", .{if (by_field) "invalid field range" else "invalid byte or character range"});
                if (n[0] == 0) fromOne(by_field);
                dash = true;
                i += 1;
            } else if (std.ascii.isDigit(c)) {
                const from = i;
                while (i < l.len and std.ascii.isDigit(l[i])) i += 1;
                const v = std.fmt.parseInt(u64, l[from..i], 10) catch end_of_line;
                if (v == end_of_line) core.usageErr(1, "{s} {f} is too large", .{
                    if (by_field) "field number" else "byte/character offset", core.q(l[from..i]),
                });
                n[@intFromBool(dash)] = v;
            } else core.usageErr(1, "{s} {f}", .{
                if (by_field) "invalid field value" else "invalid byte/character position", core.q(l[i..]),
            });
        }
        if (dash) {
            if (n[0] == null and n[1] == null) core.usageErr(1, "invalid range with no endpoint: -", .{});
            const lo = n[0] orelse 1;
            const hi = n[1] orelse end_of_line;
            if (hi < lo) core.usageErr(1, "invalid decreasing range", .{});
            r.append(core.arena, .{ .lo = lo, .hi = hi }) catch core.oom();
        } else {
            const v = n[0] orelse 0;
            if (v == 0) fromOne(by_field);
            r.append(core.arena, .{ .lo = v, .hi = v }) catch core.oom();
        }
        if (i == l.len) break;
        i += 1;
    }
    std.mem.sort(Range, r.items, {}, struct {
        fn less(_: void, a: Range, b: Range) bool {
            return a.lo < b.lo;
        }
    }.less);
    // Overlapping ranges are joined. Adjacent ones stay apart, because
    // --output-delimiter goes between them.
    var n: usize = 1;
    for (r.items[1..]) |x| {
        const last = &r.items[n - 1];
        if (x.lo <= last.hi) {
            last.hi = @max(last.hi, x.hi);
        } else {
            r.items[n] = x;
            n += 1;
        }
    }
    const used = r.items[0..n];
    return if (complement) invert(used) else used;
}

fn fromOne(by_field: bool) noreturn {
    core.usageErr(1, "{s} are numbered from 1", .{if (by_field) "fields" else "byte/character positions"});
}

fn invert(r: []const Range) []const Range {
    var o: std.ArrayListUnmanaged(Range) = .empty;
    var from: u64 = 1;
    for (r) |x| {
        if (x.lo > from) o.append(core.arena, .{ .lo = from, .hi = x.lo - 1 }) catch core.oom();
        if (x.hi == end_of_line) return o.items;
        from = x.hi + 1;
    }
    o.append(core.arena, .{ .lo = from, .hi = end_of_line }) catch core.oom();
    return o.items;
}

/// Bytes are handled block by block, so a line may have any length.
fn bytes(fd: core.sys.fd_t) !void {
    const out = core.out;
    var done: u64 = 0; // bytes of this line already seen
    var r: usize = 0; // first range not finished
    var printed = false;
    while (true) {
        const n = try text.read(fd, &buf);
        if (n == 0) break;
        var rest: []const u8 = buf[0..n];
        while (rest.len > 0) {
            const nl = std.mem.indexOfScalar(u8, rest, eol);
            const line = rest[0 .. nl orelse rest.len];
            const last = done + line.len;
            while (r < ranges.len and ranges[r].lo <= last) : (r += 1) {
                const x = ranges[r];
                if (x.hi > done) {
                    const from = @max(x.lo, done + 1);
                    if (separator) |s| {
                        if (printed and from == x.lo) out.write(s);
                        printed = true;
                    }
                    out.write(line[@intCast(from - 1 - done)..@intCast(@min(x.hi, last) - done)]);
                }
                if (x.hi > last) break;
            }
            if (nl == null) {
                done = last;
                break;
            }
            out.byte(eol);
            rest = rest[line.len + 1 ..];
            done = 0;
            r = 0;
            printed = false;
        }
    }
    if (done > 0) out.byte(eol);
}

/// How a piece of a field ends: with the block, a delimiter or the line.
const End = enum { block, delim, line };

const Line = struct {
    field: u64 = 1,
    r: usize = 0,
    /// A selected field has been written.
    found: bool = false,
    /// Part of the current field has been handled.
    inside: bool = false,
    /// Some of the line has been read.
    begun: bool = false,

    inline fn selected(l: *Line) bool {
        while (l.r < ranges.len and ranges[l.r].hi < l.field) l.r += 1;
        return l.r < ranges.len and ranges[l.r].lo <= l.field;
    }
};

/// Start of a first field that must be kept until it is known whether the line
/// has a delimiter.
var held: std.ArrayListUnmanaged(u8) = .empty;

fn fields(fd: core.sys.fd_t) !void {
    // Without a delimiter a line is printed whole, or not at all with -s. That
    // matters while reading unless printing field 1 as it comes does the same.
    const first_selected = ranges.len > 0 and ranges[0].lo == 1;
    const hold = only_delimited == first_selected;
    const last_field = if (ranges.len > 0) ranges[ranges.len - 1].hi else 0;
    const same = delim == eol;
    // With newline as delimiter too, the last newline of the input is no delimiter.
    var pending = false;
    var l: Line = .{};
    held.clearRetainingCapacity();
    while (true) {
        const n = try text.read(fd, &buf);
        if (n == 0) break;
        const data: []const u8 = buf[0..n];
        var pos: usize = 0;
        var marks: text.Marks = .init(data, delim, eol);
        l.begun = true;
        while (marks.next()) |k| {
            if (pending) piece(&l, "", .delim, hold);
            pending = false;
            const s = data[pos..k];
            pos = k + 1;
            if (same) {
                pending = !(hold and l.field == 1);
                piece(&l, s, if (pending) .block else .delim, hold);
            } else if (data[k] == eol) {
                piece(&l, s, .line, hold);
                l.begun = pos < data.len;
            } else {
                piece(&l, s, .delim, hold);
                if (l.field > last_field) {
                    // Nothing more is wanted from this line.
                    pos = std.mem.indexOfScalarPos(u8, data, pos, eol) orelse data.len;
                    marks.skipTo(pos);
                }
            }
        }
        if (pos < data.len) {
            if (pending) piece(&l, "", .delim, hold);
            pending = false;
            piece(&l, data[pos..], .block, hold);
        }
    }
    if (l.begun) piece(&l, "", .line, hold);
}

inline fn piece(l: *Line, s: []const u8, end: End, hold: bool) void {
    const out = core.out;
    if (hold and l.field == 1) {
        switch (end) {
            .block => return held.appendSlice(core.arena, s) catch core.oom(),
            .delim => {
                if (l.selected()) {
                    out.write(held.items);
                    out.write(s);
                    l.found = true;
                }
                l.field = 2;
            },
            .line => {
                if (!only_delimited) {
                    out.write(held.items);
                    out.write(s);
                    out.byte(eol);
                }
                l.* = .{};
            },
        }
        if (held.items.len > 0) held.clearRetainingCapacity();
        return;
    }
    if (l.selected()) {
        if (!l.inside and l.found) out.write(separator.?);
        l.found = true;
        out.write(s);
    }
    l.inside = end == .block;
    switch (end) {
        .block => {},
        .delim => l.field += 1,
        .line => {
            if (l.found or !(only_delimited and l.field == 1)) out.byte(eol);
            l.* = .{};
        },
    }
}
