//! zawk - run programs in the awk language, after POSIX and GNU awk.

const std = @import("std");
const core = @import("core");
const parse = @import("parse.zig");
const values = @import("value.zig");
const sys = core.sys;
const regex = core.regex;
const float = core.text.float;
const Expr = parse.Expr;
const Stmt = parse.Stmt;
const Value = values.Value;
const Str = values.Str;
const Array = values.Array;
const gpa = values.gpa;

pub const std_options = core.std_options;

const help =
    \\Usage: zawk [OPTION]... 'PROGRAM' [FILE | VAR=VALUE]...
    \\  or:  zawk [OPTION]... -f PROGRAMFILE [FILE | VAR=VALUE]...
    \\Run an awk program on each line of the FILEs, or of standard input.
    \\
    \\  -f, --file=PROGRAMFILE        read the program from a file; may be repeated
    \\  -F, --field-separator=FS      separate fields by FS, a regular expression
    \\  -v, --assign=VAR=VALUE        set a variable before the program starts
    \\  -e, --source=PROGRAM          program text; may be mixed with -f
    \\  -S, --sandbox                 no system(), no redirection, no input but the FILEs
    \\      --help                    display this help and exit
    \\  -V, --version                 output version information and exit
    \\
    \\Example: zawk -F: '{ print $1 }' /etc/passwd
    \\
;

const fatal_status = 2;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zawk", help, run);
}

const O = enum { file, separator, assign, source, sandbox, ignored, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .file, .s = 'f', .l = "file", .arg = .required },
    .{ .id = .separator, .s = 'F', .l = "field-separator", .arg = .required },
    .{ .id = .assign, .s = 'v', .l = "assign", .arg = .required },
    .{ .id = .source, .s = 'e', .l = "source", .arg = .required },
    .{ .id = .sandbox, .s = 'S', .l = "sandbox" },
    // GNU's switches for what is always on here, or without effect.
    .{ .id = .ignored, .s = 'P', .l = "posix" },
    .{ .id = .ignored, .s = 'r', .l = "re-interval" },
    .{ .id = .ignored, .s = 'c', .l = "traditional" },
    .{ .id = .ignored, .s = 'b', .l = "characters-as-bytes" },
    .{ .id = .ignored, .s = 'O', .l = "optimize" },
    .{ .id = .ignored, .s = 't', .l = "lint-old" },
    .{ .id = .help, .s = 'h', .l = "help" },
    .{ .id = .version, .s = 'V', .l = "version" },
};

// ── Variables ───────────────────────────────────────────────────────────────

/// Variables with a meaning of their own come first, in this order.
const Special = enum(u32) { NF, NR, FNR, FS, OFS, ORS, RS, SUBSEP, CONVFMT, OFMT, RSTART, RLENGTH, FILENAME, RT, IGNORECASE, FIELDWIDTHS, FPAT, ARGIND, ERRNO, ARGC, ARGV, ENVIRON, PROCINFO };
const special_count = std.enums.values(Special).len;

var prog: parse.Program = .{};
var scalars: []Value = &.{};
var tables: []Array = &.{};

const Slot = union(enum) {
    scalar: Value,
    /// The caller's.
    array: *Array,
    /// Made for this call.
    own: *Array,
};
/// Slots of the function being run.
var slots: []Slot = &.{};
var result: Value = .{};
var sandbox = false;
var stack_base: usize = 0;
/// What a program may use of the stack, which is 8 MB on most systems.
const stack_limit = 6 << 20;

/// Ways out of an expression, as next and exit work inside functions too.
const Leave = error{ Next, NextFile, Exit };
const Flow = enum { on, break_, continue_, return_ };

var exit_status: u8 = 0;

fn at(s: Special) *Value {
    return &scalars[@intFromEnum(s)];
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    core.warn("fatal: " ++ fmt, args);
    core.exit(fatal_status);
}

fn setText(s: Special, t: []const u8) void {
    const v = at(s);
    v.drop();
    v.* = .text(t);
}

fn setNumber(s: Special, n: f64) void {
    const v = at(s);
    v.drop();
    v.* = .num(n);
}

/// A special variable's text. Valid until it changes; numbers are converted for good.
fn textOf(s: Special) []const u8 {
    const v = at(s);
    if (v.s == null) {
        const t = string(v.*);
        v.s = t;
        v.kind = .string;
    }
    return v.s.?.bytes();
}

fn table(v: parse.Var) *Array {
    if (!v.local) return &tables[v.i];
    return switch (slots[v.i]) {
        .array, .own => |a| a,
        .scalar => fatal("attempt to use a scalar parameter as an array", .{}),
    };
}

/// After a special variable was assigned to.
fn changed(i: u32) void {
    switch (@as(Special, @enumFromInt(i))) {
        .NF => {
            const n = values.toInt(at(.NF).number());
            if (n < 0) fatal("NF set to negative value", .{});
            if (n > 50_000_000) fatal("NF set to {d}, which is too many fields", .{n});
            setFieldCount(@intCast(n));
        },
        .FS => separator.set(.fs),
        .FIELDWIDTHS => separator.set(.widths),
        .FPAT => separator.set(.pattern),
        .RS => rs_known = false,
        .IGNORECASE => {
            icase = at(.IGNORECASE).truth();
            forgetPatterns();
        },
        else => {},
    }
}

// ── Program start ───────────────────────────────────────────────────────────

fn run(args: []const []const u8) u8 {
    stack_base = @frameAddress();
    for (std.enums.values(Special)) |s| std.debug.assert(prog.global(@tagName(s)) == @intFromEnum(s));

    const Source = struct { text: []const u8, where: []const u8 };
    var sources: std.ArrayListUnmanaged(Source) = .empty;
    var assigns: std.ArrayListUnmanaged([]const u8) = .empty;
    var fs: ?[]const u8 = null;
    var p: P = .init(args, &options);
    p.posix = true;
    p.usage_status = 1;
    while (p.next()) |o| switch (o.id) {
        .file => {
            const f = o.value.?;
            const text = (if (std.mem.eql(u8, f, "-")) core.input.readAll(0) else core.input.readFile(f)) catch |e|
                fatal("cannot open source file `{s}' for reading: {s}", .{ f, core.errno.message(e) });
            sources.append(core.arena, .{ .text = text, .where = f }) catch core.oom();
        },
        .source => sources.append(core.arena, .{ .text = o.value.?, .where = "cmd. line" }) catch core.oom(),
        .separator => fs = o.value.?,
        .assign => assigns.append(core.arena, o.value.?) catch core.oom(),
        .sandbox => sandbox = true,
        .ignored => {},
        .help => core.help(),
        .version => core.version(),
    };
    var operands = p.operands.items;
    if (sources.items.len == 0) {
        if (operands.len == 0) {
            core.errOut().write(help);
            return 1;
        }
        sources.append(core.arena, .{ .text = operands[0], .where = "cmd. line" }) catch core.oom();
        operands = operands[1..];
    }

    var parser: parse.Parser = .{ .src = "", .where = "", .prog = &prog, .check = &checkPattern };
    for (sources.items) |s| {
        parser.src = s.text;
        parser.where = s.where;
        parser.i = 0;
        parser.line = 1;
        parser.program();
    }
    parser.resolve();
    for (sources.items) |x| if (std.mem.indexOf(u8, x.text, "RT") != null) {
        wants_rt = true;
    };

    // Assignments among the operands may name variables that the program does not.
    for (assigns.items) |a| if (std.mem.indexOfScalar(u8, a, '=')) |k| {
        _ = prog.global(a[0..k]);
    };
    for (operands) |a| if (assignment(a)) |k| {
        _ = prog.global(a[0..k]);
    };
    for ([_]Special{ .ARGV, .ENVIRON, .PROCINFO }) |s| prog.globals.items[@intFromEnum(s)].array = true;
    scalars = core.alloc(Value, prog.globals.items.len);
    @memset(scalars, .{});
    tables = core.alloc(Array, prog.globals.items.len);
    @memset(tables, .{});

    record = .of("");
    setText(.FS, " ");
    setText(.OFS, " ");
    setText(.ORS, "\n");
    setText(.RS, "\n");
    setText(.SUBSEP, "\x1c");
    setText(.CONVFMT, "%.6g");
    setText(.OFMT, "%.6g");
    for ([_]Special{ .NF, .NR, .FNR, .RSTART, .ARGIND, .IGNORECASE }) |s| setNumber(s, 0);
    setNumber(.RLENGTH, -1);
    setText(.FPAT, "[^[:space:]]+");
    if (fs) |x| {
        setText(.FS, parse.unescape(x));
        separator.set(.fs);
    }
    const env = &tables[@intFromEnum(Special.ENVIRON)];
    for (core.environ) |e| {
        const x = std.mem.span(e.?);
        const k = std.mem.indexOfScalar(u8, x, '=') orelse continue;
        env.get(x[0..k]).* = .input(x[k + 1 ..]);
    }
    const argv = &tables[@intFromEnum(Special.ARGV)];
    argv.get("0").* = .text(core.name);
    var b: [24]u8 = undefined;
    for (operands, 1..) |x, i| argv.get(std.fmt.bufPrint(&b, "{d}", .{i}) catch unreachable).* = .input(x);
    setNumber(.ARGC, @floatFromInt(operands.len + 1));
    for (assigns.items) |a| {
        const k = assignment(a) orelse fatal("`{s}' argument to `-v' not in `var=value' form", .{a});
        assign(a[0..k], a[k + 1 ..]);
    }

    exit_status = 0;
    whole() catch {};
    if (!in_end) {
        in_end = true;
        for (prog.end.items) |x| _ = block(x) catch break;
    }
    closeAll();
    core.out.flush();
    return exit_status;
}

var in_end = false;

/// Everything up to END.
fn whole() Leave!void {
    for (prog.begin.items) |b| _ = try block(b);
    if (prog.rules.items.len == 0 and prog.end.items.len == 0 and prog.beginfile.items.len == 0 and prog.endfile.items.len == 0) return error.Exit;
    while (try nextMain()) {
        rules() catch |e| switch (e) {
            error.Next => {},
            error.NextFile => try skipFile(),
            error.Exit => return e,
        };
        if (core.out.failed()) return error.Exit;
    }
}

fn rules() Leave!void {
    for (prog.rules.items) |*r| {
        if (r.pattern) |pattern| {
            if (r.end) |end| {
                if (!r.active) {
                    if (!try truth(pattern)) continue;
                    r.active = true;
                }
                if (try truth(end)) r.active = false;
            } else if (!try truth(pattern)) continue;
        }
        if (r.body) |b| {
            _ = try block(b);
        } else {
            core.out.write(theRecord());
            core.out.write(textOf(.ORS));
        }
    }
}

/// Length of the name in "NAME=...", or null.
fn assignment(s: []const u8) ?usize {
    const k = std.mem.indexOfScalar(u8, s, '=') orelse return null;
    if (k == 0 or std.ascii.isDigit(s[0])) return null;
    for (s[0..k]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
    return k;
}

fn assign(name: []const u8, value: []const u8) void {
    const i = prog.names.get(name) orelse return;
    if (prog.globals.items[i].array) fatal("cannot use array `{s}' as a variable", .{name});
    for (prog.functions.items) |f| if (std.mem.eql(u8, f.name, name)) fatal("cannot use function name `{s}' as variable name", .{name});
    scalars[i].drop();
    scalars[i] = .input(parse.unescape(value));
    if (i < special_count) changed(i);
}

// ── Patterns ────────────────────────────────────────────────────────────────

const Compiled = struct { re: regex.Regex, arena: std.heap.ArenaAllocator };
/// Patterns written in the program, by where they stand.
var fixed: std.AutoHashMapUnmanaged(usize, *regex.Regex) = .empty;
/// Patterns made while running.
var made: std.StringHashMapUnmanaged(*Compiled) = .empty;
var icase = false;

fn forgetPatterns() void {
    fixed.clearRetainingCapacity();
    forgetMade();
    separator.known = false;
    rs_known = false;
}

fn forgetMade() void {
    var it = made.iterator();
    while (it.next()) |e| e.value_ptr.*.arena.deinit();
    made.clearRetainingCapacity();
}

fn compile(a: std.mem.Allocator, text: []const u8) regex.Regex {
    const s = translate(a, text);
    return regex.Regex.compile(a, s, .{ .syntax = .extended, .icase = icase, .utf8 = core.utf8 }) catch |e|
        fatal("invalid regexp: {s}: /{s}/", .{ regex.message(e), text });
}

fn dynamic(text: []const u8) *regex.Regex {
    if (made.get(text)) |c| return &c.re;
    if (made.count() >= 500) forgetMade();
    const c = core.arena.create(Compiled) catch core.oom();
    c.arena = .init(std.heap.page_allocator);
    const a = c.arena.allocator();
    c.re = compile(a, text);
    made.put(core.arena, a.dupe(u8, text) catch core.oom(), c) catch core.oom();
    return &c.re;
}

fn written(text: []const u8) *regex.Regex {
    const e = fixed.getOrPut(core.arena, @intFromPtr(text.ptr)) catch core.oom();
    if (!e.found_existing) {
        e.value_ptr.* = core.arena.create(regex.Regex) catch core.oom();
        e.value_ptr.*.* = compile(core.arena, text);
    }
    return e.value_ptr.*;
}

/// Write an awk pattern the way the shared engine reads it: awk's escapes work in
/// brackets too, and stand for characters that are then ordinary.
fn translate(a: std.mem.Allocator, s: []const u8) []const u8 {
    var b: std.ArrayListUnmanaged(u8) = .empty;
    const add = struct {
        fn f(l: *std.ArrayListUnmanaged(u8), al: std.mem.Allocator, x: []const u8) void {
            l.appendSlice(al, x) catch core.oom();
        }
    }.f;
    var i: usize = 0;
    var bracket = false;
    while (i < s.len) {
        const c = s[i];
        if (c == '\\' and i + 1 < s.len) {
            const n = s[i + 1];
            i += 2;
            const x: u8 = switch (n) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                'a' => 7,
                'b' => 8,
                'f' => 12,
                'v' => 11,
                '0'...'7' => oct: {
                    var v: u32 = n - '0';
                    var k: usize = 1;
                    while (k < 3 and i < s.len and s[i] >= '0' and s[i] <= '7') : (k += 1) {
                        v = v * 8 + (s[i] - '0');
                        i += 1;
                    }
                    break :oct @truncate(v);
                },
                'y', 'B', '<', '>', 'w', 'W', 's', 'S', '`', '\'' => {
                    if (bracket) {
                        add(&b, a, if (n == 'w') "[:alnum:]_" else if (n == 's') "[:space:]" else s[i - 1 ..][0..1]);
                    } else {
                        add(&b, a, &.{ '\\', if (n == 'y') 'b' else n });
                    }
                    continue;
                },
                else => n,
            };
            literal(&b, a, x, bracket);
            continue;
        }
        i += 1;
        if (bracket) {
            if (c == '[' and i < s.len and std.mem.indexOfScalar(u8, ":.=", s[i]) != null) {
                if (std.mem.indexOfPos(u8, s, i + 1, &.{ s[i], ']' })) |e| {
                    add(&b, a, s[i - 1 .. e + 2]);
                    i = e + 2;
                    continue;
                }
            }
            if (c == '[') {
                literal(&b, a, c, true);
                continue;
            }
            if (c == ']') bracket = false;
            add(&b, a, &.{c});
            continue;
        }
        add(&b, a, &.{c});
        if (c == '[') {
            bracket = true;
            if (i < s.len and s[i] == '^') {
                add(&b, a, "^");
                i += 1;
            }
            if (i < s.len and s[i] == ']') {
                add(&b, a, "[.].]");
                i += 1;
            }
        }
    }
    return b.items;
}

fn literal(b: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, c: u8, bracket: bool) void {
    if (bracket) {
        if (std.mem.indexOfScalar(u8, "]^[-\\", c) != null) {
            b.appendSlice(a, &.{ '[', '.', c, '.', ']' }) catch core.oom();
        } else b.append(a, c) catch core.oom();
        return;
    }
    if (std.mem.indexOfScalar(u8, ".[]()*+?{}|^$\\", c) != null) b.append(a, '\\') catch core.oom();
    b.append(a, c) catch core.oom();
}

fn checkPattern(text: []const u8) void {
    _ = regex.Regex.compile(core.arena, translate(core.arena, text), .{ .syntax = .extended, .utf8 = core.utf8 }) catch |e|
        core.die(1, "error: {s}: /{s}/", .{ regex.message(e), text });
}

/// The pattern an operand stands for.
fn patternOf(e: *Expr) Leave!*regex.Regex {
    if (e.* == .regex) return written(e.regex);
    if (e.* == .group and e.group.* == .regex) return written(e.group.regex);
    const t = string(try eval(e));
    defer t.drop();
    return dynamic(t.bytes());
}

fn found(re: *regex.Regex, s: []const u8) bool {
    const hit = re.matches(s);
    if (re.gave_up) fatal("a back-reference needed too many steps", .{});
    return hit;
}

// ── The record and its fields ───────────────────────────────────────────────

var record: *Str = undefined;
/// Whether `record` agrees with the fields, and the fields with it.
var record_known = true;
var fields_known = true;
var fields: std.ArrayListUnmanaged(Field) = .empty;
/// The text that fields lie in which have not been looked at.
var source: ?*Str = null;

/// A field is a piece of the record until someone asks for its value.
const Field = struct {
    from: usize = 0,
    len: usize = 0,
    value: Value = .{},

    fn get(f: *Field) *Value {
        if (f.value.kind == .none) f.value = .input(source.?.bytes()[f.from..][0..f.len]);
        return &f.value;
    }
};

const Separator = struct {
    const Way = enum { fs, widths, pattern };
    way: Way = .fs,
    known: bool = false,
    kind: enum { blank, tab_like, char, regex, each } = .blank,
    char: u8 = 0,
    re: *regex.Regex = undefined,

    fn set(s: *Separator, w: Way) void {
        // The record being worked on keeps the separator it was read with.
        splitRecord();
        s.way = w;
        s.known = false;
    }

    fn learn(s: *Separator, fs: []const u8) void {
        if (fs.len == 1 and fs[0] == ' ') {
            s.kind = .blank;
        } else if (fs.len == 0) {
            s.kind = .each;
        } else if (fs.len == 1) {
            s.kind = .char;
            s.char = fs[0];
        } else {
            s.kind = .regex;
            s.re = dynamic(fs);
        }
    }
};
var separator: Separator = .{};
var paragraphs = false;

fn setRecord(t: *Str) void {
    record.drop();
    record = t;
    record_known = true;
    fields_known = false;
}

fn dropFields() void {
    for (fields.items) |f| f.value.drop();
    fields.clearRetainingCapacity();
    if (source) |x| x.drop();
    source = null;
}

fn addField(s: []const u8) void {
    fields.append(gpa, .{ .from = @intFromPtr(s.ptr) - @intFromPtr(source.?.bytes().ptr), .len = s.len }) catch core.oom();
}

fn splitRecord() void {
    if (fields_known) return;
    fields_known = true;
    dropFields();
    source = record.ref();
    const s = record.bytes();
    switch (separator.way) {
        .fs => {
            if (!separator.known) {
                separator.learn(textOf(.FS));
                separator.known = separator.kind != .regex;
            }
            splitBy(&separator, s, paragraphs, {}, onField);
        },
        .widths => {
            var it = std.mem.tokenizeAny(u8, textOf(.FIELDWIDTHS), " \t\n,");
            var i: usize = 0;
            while (it.next()) |w| {
                if (i >= s.len) break;
                var n = w;
                if (std.mem.indexOfScalar(u8, w, ':')) |k| {
                    i = @min(s.len, i +| (std.fmt.parseInt(usize, w[0..k], 10) catch 0));
                    n = w[k + 1 ..];
                }
                const len = if (std.mem.eql(u8, n, "*")) s.len else std.fmt.parseInt(usize, n, 10) catch
                    fatal("invalid FIELDWIDTHS value, for field {d}, near `{s}'", .{ fields.items.len + 1, w });
                const e = @min(s.len, i +| len);
                addField(s[i..e]);
                i = e;
            }
        },
        .pattern => {
            const re = dynamic(textOf(.FPAT));
            var i: usize = 0;
            var caps: [1]?regex.Span = undefined;
            var last: ?usize = null;
            while (i <= s.len and re.search(s, i, &caps)) {
                const m = caps[0].?;
                if (m.end > m.start or last == null or last.? != m.start) addField(s[m.start..m.end]);
                last = m.end;
                i = if (m.end > m.start) m.end else m.end + 1;
            }
        },
    }
    setNumber(.NF, @floatFromInt(fields.items.len));
}

fn onField(_: void, s: []const u8, _: []const u8) void {
    addField(s);
}

/// Divide `s`, giving `each` every part with the separator that follows it.
fn splitBy(sep: *const Separator, s: []const u8, lines: bool, context: anytype, each: fn (@TypeOf(context), []const u8, []const u8) void) void {
    if (s.len == 0) return;
    switch (sep.kind) {
        .blank, .tab_like => {
            var i: usize = 0;
            while (i < s.len and blank(s[i])) i += 1;
            while (i < s.len) {
                const from = i;
                while (i < s.len and !blank(s[i])) i += 1;
                const end = i;
                while (i < s.len and blank(s[i])) i += 1;
                each(context, s[from..end], s[end..i]);
            }
        },
        .char => {
            var from: usize = 0;
            for (s, 0..) |c, i| if (c == sep.char or (lines and c == '\n')) {
                each(context, s[from..i], s[i..][0..1]);
                from = i + 1;
            };
            each(context, s[from..], "");
        },
        .each => {
            var i: usize = 0;
            while (i < s.len) {
                const n = regex.decode(s, i, core.utf8).len;
                each(context, s[i..][0..n], "");
                i += n;
            }
        },
        .regex => {
            var from: usize = 0;
            var i: usize = 0;
            var caps: [1]?regex.Span = undefined;
            while (i < s.len) {
                var m: ?regex.Span = if (sep.re.search(s, i, &caps)) caps[0].? else null;
                if (lines) if (std.mem.indexOfScalarPos(u8, s, i, '\n')) |k| if (m == null or k < m.?.start) {
                    m = .{ .start = k, .end = k + 1 };
                };
                const x = m orelse break;
                if (x.end == x.start) {
                    // Nothing separates nothing.
                    i = x.end + 1;
                    continue;
                }
                each(context, s[from..x.start], s[x.start..x.end]);
                from = x.end;
                i = x.end;
            }
            each(context, s[from..], "");
        },
    }
}

fn blank(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n';
}

fn setFieldCount(n: usize) void {
    const given = at(.NF).number();
    splitRecord();
    while (fields.items.len > n) fields.pop().?.value.drop();
    while (fields.items.len < n) fields.append(gpa, .{ .value = .text("") }) catch core.oom();
    setNumber(.NF, given);
    record_known = false;
}

/// $0, put together again if a field has changed.
fn theRecord() []const u8 {
    if (!record_known) {
        record_known = true;
        scratch.clearRetainingCapacity();
        const sep = textOf(.OFS);
        for (fields.items, 0..) |f, i| {
            if (i > 0) put(sep);
            if (f.value.kind == .none) put(source.?.bytes()[f.from..][0..f.len]) else putValue(f.value, .CONVFMT);
        }
        record.drop();
        record = .of(scratch.items);
    }
    return record.bytes();
}

fn getField(n: i64) Value {
    if (n < 0) fatal("attempt to access field {d}", .{n});
    if (n == 0) {
        _ = theRecord();
        return .{ .kind = .input, .s = record.ref() };
    }
    splitRecord();
    if (n > fields.items.len) return .{};
    const f = fields.items[@intCast(n - 1)].get();
    f.settle();
    return f.copy();
}

/// Takes over `v`.
fn setField(n: i64, v: Value) void {
    if (n < 0) fatal("attempt to access field {d}", .{n});
    if (n == 0) {
        const t = string(v);
        setRecord(t);
        return;
    }
    if (n > 50_000_000) fatal("field {d} is too far out", .{n});
    splitRecord();
    if (n > fields.items.len) {
        while (fields.items.len < n) fields.append(gpa, .{ .value = .text("") }) catch core.oom();
        setNumber(.NF, @floatFromInt(fields.items.len));
    }
    const f = &fields.items[@intCast(n - 1)].value;
    f.drop();
    f.* = v;
    // Never assigned is still an answer, not a question.
    if (v.kind == .none) f.* = .{ .kind = .string, .s = .of("") };
    record_known = false;
}

// ── Reading records ─────────────────────────────────────────────────────────

const Reader = struct {
    fd: sys.fd_t,
    buf: []u8 = &.{},
    start: usize = 0,
    end: usize = 0,
    eof: bool = false,
    failed: bool = false,
    pid: ?sys.pid_t = null,

    /// Read more, moving what is left to the front. False at the end.
    fn more(r: *Reader) bool {
        if (r.eof) return false;
        if (r.start > 0) {
            std.mem.copyForwards(u8, r.buf[0 .. r.end - r.start], r.buf[r.start..r.end]);
            r.end -= r.start;
            r.start = 0;
        }
        if (r.end == r.buf.len) {
            const b = gpa.alloc(u8, @max(65536, r.buf.len * 2)) catch core.oom();
            @memcpy(b[0..r.end], r.buf[0..r.end]);
            gpa.free(r.buf);
            r.buf = b;
        }
        const n = sys.read(r.fd, r.buf[r.end..]) catch |e| {
            r.failed = true;
            r.eof = true;
            setText(.ERRNO, core.errno.message(e));
            return false;
        };
        if (n == 0) r.eof = true;
        r.end += n;
        return n > 0;
    }

    /// The next record, valid until the following call. Sets RT.
    fn next(r: *Reader) ?[]const u8 {
        learnRecords();
        switch (rs_kind) {
            .char => {
                var seen: usize = 0;
                while (true) {
                    const have = r.buf[r.start..r.end];
                    if (std.mem.indexOfScalarPos(u8, have, seen, rs_char)) |k| {
                        r.start += k + 1;
                        if (wants_rt) setText(.RT, have[k..][0..1]);
                        return have[0..k];
                    }
                    seen = have.len;
                    if (!r.more()) return r.last();
                }
            },
            .paragraph => {
                while (true) {
                    while (r.start < r.end and r.buf[r.start] == '\n') r.start += 1;
                    if (r.start < r.end or !r.more()) break;
                }
                var seen: usize = 0;
                while (true) {
                    const have = r.buf[r.start..r.end];
                    if (std.mem.indexOfPos(u8, have, seen, "\n\n")) |k| {
                        // All further newlines belong to the separator.
                        var e = k + 2;
                        while (e < have.len and have[e] == '\n') e += 1;
                        if (e == have.len and r.more()) continue;
                        const now = r.buf[r.start..r.end];
                        r.start += e;
                        if (wants_rt) setText(.RT, now[k..e]);
                        return now[0..k];
                    }
                    seen = have.len -| 1;
                    if (!r.more()) {
                        const l = r.last() orelse return null;
                        return if (std.mem.endsWith(u8, l, "\n")) l[0 .. l.len - 1] else l;
                    }
                }
            },
            .regex => {
                while (true) {
                    const have = r.buf[r.start..r.end];
                    var caps: [1]?regex.Span = undefined;
                    if (have.len > 0 and rs_re.search(have, 0, &caps)) {
                        const m = caps[0].?;
                        // A match at the end of what is here might go on.
                        if (m.end < have.len or r.eof) {
                            if (m.end > m.start) {
                                r.start += m.end;
                                if (wants_rt) setText(.RT, have[m.start..m.end]);
                                return have[0..m.start];
                            }
                            if (r.eof) return r.last();
                        }
                    }
                    if (!r.more() and r.start == r.end) return null;
                    if (r.eof and r.start < r.end and !rs_re.matches(r.buf[r.start..r.end])) {
                        const l = r.last() orelse return null;
                        return l;
                    }
                }
            },
        }
    }

    fn last(r: *Reader) ?[]const u8 {
        if (r.start == r.end) return null;
        defer r.start = r.end;
        if (wants_rt) setText(.RT, "");
        return r.buf[r.start..r.end];
    }
};

var rs_known = false;
var rs_kind: enum { char, paragraph, regex } = .char;
var rs_char: u8 = '\n';
var rs_re: *regex.Regex = undefined;
/// Whether the program names RT, which costs a little for every record.
var wants_rt = false;

fn learnRecords() void {
    if (rs_known and rs_kind != .regex) return;
    rs_known = true;
    const rs = textOf(.RS);
    paragraphs = rs.len == 0;
    if (rs.len == 0) {
        rs_kind = .paragraph;
    } else if (rs.len == 1) {
        rs_kind = .char;
        rs_char = rs[0];
    } else {
        rs_kind = .regex;
        rs_re = dynamic(rs);
    }
}

var main_reader: ?Reader = null;
var main_buffer: []u8 = &.{};
var argument: usize = 0;
var any_file = false;

/// Go on to the next operand that is a file. False when there is none.
fn openNext() Leave!bool {
    var b: [24]u8 = undefined;
    while (true) {
        argument += 1;
        if (argument >= values.toInt(at(.ARGC).number())) {
            if (any_file) return false;
            any_file = true;
            main_reader = .{ .fd = 0, .buf = main_buffer };
            setNumber(.FNR, 0);
            for (prog.beginfile.items) |x| _ = try block(x);
            return true;
        }
        const key = std.fmt.bufPrint(&b, "{d}", .{argument}) catch unreachable;
        const v = tables[@intFromEnum(Special.ARGV)].find(key) orelse continue;
        const name = string(v.*);
        const s = name.bytes();
        if (s.len == 0) continue;
        if (assignment(s)) |k| {
            assign(s[0..k], s[k + 1 ..]);
            continue;
        }
        any_file = true;
        setNumber(.ARGIND, @floatFromInt(argument));
        const fd: sys.fd_t = if (std.mem.eql(u8, s, "-") or std.mem.eql(u8, s, "/dev/stdin")) 0 else sys.open(s, .{}) catch |e| {
            fatal("cannot open file `{s}' for reading: {s}", .{ s, core.errno.message(e) });
        };
        if (sys.fstat(fd) catch null) |st| if (st.isDir()) {
            core.warn("warning: command line argument `{s}' is a directory: skipped", .{s});
            if (fd != 0) sys.close(fd);
            continue;
        };
        setText(.FILENAME, s);
        main_reader = .{ .fd = fd, .buf = main_buffer };
        setNumber(.FNR, 0);
        for (prog.beginfile.items) |x| _ = block(x) catch |e| switch (e) {
            error.NextFile => {
                closeMain();
                break;
            },
            else => return e,
        };
        if (main_reader == null) continue;
        return true;
    }
}

fn closeMain() void {
    const r = &(main_reader orelse return);
    if (r.failed) {
        core.warn("error reading input file `{s}': {s}", .{ textOf(.FILENAME), textOf(.ERRNO) });
        exit_status = fatal_status;
    }
    if (r.fd != 0) sys.close(r.fd);
    main_buffer = r.buf;
    main_reader = null;
}

fn skipFile() Leave!void {
    for (prog.endfile.items) |x| _ = try block(x);
    closeMain();
}

/// The next record of the main input as text, or null at its end.
fn mainRecord() Leave!?[]const u8 {
    while (true) {
        if (main_reader == null and !try openNext()) return null;
        if (main_reader.?.next()) |t| {
            setNumber(.NR, at(.NR).number() + 1);
            setNumber(.FNR, at(.FNR).number() + 1);
            return t;
        }
        try skipFile();
    }
}

fn nextMain() Leave!bool {
    const t = try mainRecord() orelse return false;
    setRecord(.of(t));
    return true;
}

// ── Other files and commands ────────────────────────────────────────────────

const Sink = struct { out: *core.Out, pid: ?sys.pid_t, kind: parse.Redirect };
var sinks: std.StringArrayHashMapUnmanaged(Sink) = .empty;
var readers: std.StringHashMapUnmanaged(*Reader) = .empty;

fn flushAll() void {
    core.out.flush();
    for (sinks.values()) |s| s.out.flush();
}

/// Start a shell command with one end of a pipe as its input or output.
fn popen(command: []const u8, writes: bool) struct { sys.fd_t, sys.pid_t } {
    flushAll();
    const p = sys.pipe() catch |e| fatal("cannot open pipe `{s}': {s}", .{ command, core.errno.message(e) });
    const pid = sys.fork() catch |e| fatal("cannot run `{s}': {s}", .{ command, core.errno.message(e) });
    if (pid == 0) {
        if (writes) sys.dup2(p[1], 1) catch sys.exit(127) else sys.dup2(p[0], 0) catch sys.exit(127);
        shell(command);
    }
    sys.close(p[@intFromBool(writes)]);
    return .{ p[@intFromBool(!writes)], pid };
}

fn shell(command: []const u8) noreturn {
    const argv = core.arena.allocSentinel(?[*:0]const u8, 3, null) catch sys.exit(127);
    argv[0] = "sh";
    argv[1] = "-c";
    argv[2] = core.dupeZ(command);
    sys.exit(core.proc.execStatus(core.proc.execPath("/bin/sh", argv, core.environ, "")));
}

fn waitFor(pid: sys.pid_t) f64 {
    const w = sys.wait(pid, .{}, false) catch return -1;
    return switch (w.?.exit) {
        .exited => |s| @floatFromInt(s),
        .signaled => |s| 256 + @as(f64, @floatFromInt(s)),
        .stopped => -1,
    };
}

fn sinkFor(kind: parse.Redirect, name: []const u8) *core.Out {
    if (sinks.getPtr(name)) |s| return s.out;
    if (sandbox) fatal("redirection not allowed in sandbox mode", .{});
    if (name.len == 0) fatal("expression for redirection has null string value", .{});
    if (kind != .pipe and (std.mem.eql(u8, name, "/dev/stdout") or std.mem.eql(u8, name, "-"))) return core.out;
    const o = core.arena.create(core.Out) catch core.oom();
    var pid: ?sys.pid_t = null;
    var fd: sys.fd_t = 2;
    if (kind == .pipe) {
        fd, pid = popen(name, false);
    } else if (!std.mem.eql(u8, name, "/dev/stderr")) {
        fd = sys.open(name, .{ .mode = .w, .create = true, .trunc = kind == .file, .append = kind == .append }) catch |e|
            fatal("cannot redirect to `{s}': {s}", .{ name, core.errno.message(e) });
    }
    o.* = .init(fd, gpa.alloc(u8, 8192) catch core.oom());
    if (fd == 2) o.limit = 1;
    sinks.put(core.arena, core.dupe(name), .{ .out = o, .pid = pid, .kind = kind }) catch core.oom();
    return o;
}

fn closeSink(name: []const u8, s: Sink) f64 {
    s.out.flush();
    var r: f64 = 0;
    if (s.out.err) |e| {
        core.warn("warning: writing to `{s}' failed: {s}", .{ name, core.errno.message(e) });
        exit_status = fatal_status;
        r = -1;
    }
    if (s.out.fd > 2) sys.close(s.out.fd);
    gpa.free(s.out.w.buffer);
    if (s.pid) |p| r = waitFor(p);
    return r;
}

fn closeReader(r: *Reader) f64 {
    if (r.fd > 2) sys.close(r.fd);
    gpa.free(r.buf);
    return if (r.pid) |p| waitFor(p) else 0;
}

fn close(name: []const u8) f64 {
    var r: f64 = -1;
    if (sinks.getIndex(name)) |i| {
        const s = sinks.values()[i];
        r = closeSink(name, s);
        sinks.orderedRemoveAt(i);
    }
    if (readers.fetchRemove(name)) |e| r = closeReader(e.value);
    return r;
}

fn closeAll() void {
    core.out.flush();
    var it = readers.iterator();
    while (it.next()) |e| _ = closeReader(e.value_ptr.*);
    for (sinks.keys(), sinks.values()) |k, s| _ = closeSink(k, s);
}

fn getline(e: *Expr) Leave!Value {
    const g = e.getline;
    if (g.from == .input) {
        const t = try mainRecord() orelse return .num(0);
        if (g.to) |to| try store(to, .input(t)) else setRecord(.of(t));
        return .num(1);
    }
    const name = string(try eval(g.source.?));
    defer name.drop();
    const r = readers.get(name.bytes()) orelse open: {
        if (sandbox) fatal("redirection not allowed in sandbox mode", .{});
        const s = name.bytes();
        const x = core.arena.create(Reader) catch core.oom();
        if (g.from == .command) {
            const fd, const pid = popen(s, true);
            x.* = .{ .fd = fd, .pid = pid };
        } else {
            const fd: sys.fd_t = if (std.mem.eql(u8, s, "-") or std.mem.eql(u8, s, "/dev/stdin")) 0 else sys.open(s, .{}) catch |err| {
                setText(.ERRNO, core.errno.message(err));
                return .num(-1);
            };
            x.* = .{ .fd = fd };
        }
        readers.put(core.arena, core.dupe(s), x) catch core.oom();
        break :open x;
    };
    const t = r.next() orelse return .num(if (r.failed) -1 else 0);
    if (g.from == .command) setNumber(.NR, at(.NR).number() + 1);
    if (g.to) |to| try store(to, .input(t)) else setRecord(.of(t));
    return .num(1);
}

// ── Text from values ────────────────────────────────────────────────────────

/// Where text is put together. Never held across evaluation.
var scratch: std.ArrayListUnmanaged(u8) = .empty;

fn put(s: []const u8) void {
    scratch.appendSlice(gpa, s) catch core.oom();
}

const ToScratch = struct {
    pub fn byte(_: *ToScratch, c: u8) void {
        scratch.append(gpa, c) catch core.oom();
    }
    pub fn write(_: *ToScratch, s: []const u8) void {
        put(s);
    }
    pub fn splat(_: *ToScratch, c: u8, n: usize) void {
        if (n > 1 << 30) fatal("a printf width or precision is too large", .{});
        scratch.appendNTimes(gpa, c, n) catch core.oom();
    }
};
var to_scratch: ToScratch = .{};

fn putInt(n: i64) void {
    var b: [24]u8 = undefined;
    put(std.fmt.bufPrint(&b, "{d}", .{n}) catch unreachable);
}

fn putNumber(n: f64, how: Special) void {
    if (values.whole(n)) |i| return putInt(i);
    if (!std.math.isFinite(n)) return putStrange(n);
    if (n == @trunc(n)) return float.print(&to_scratch, .{ .letter = 'f', .precision = 0 }, n);
    const f = textOf(how);
    if (std.mem.eql(u8, f, "%.6g")) return float.print(&to_scratch, .{ .letter = 'g', .precision = 6 }, n);
    var v: [1]Value = .{.num(n)};
    format(f, &v);
}

fn putStrange(n: f64) void {
    put(if (std.math.signbit(n)) "-" else "+");
    put(if (std.math.isNan(n)) "nan" else "inf");
}

fn putValue(v: Value, how: Special) void {
    switch (v.kind) {
        .none => {},
        .number => putNumber(v.n, how),
        else => put(v.s.?.bytes()),
    }
}

/// The text of `v`, which is taken over.
fn string(v: Value) *Str {
    switch (v.kind) {
        .none => return .of(""),
        .number => {
            const from = scratch.items.len;
            putNumber(v.n, .CONVFMT);
            defer scratch.items.len = from;
            return .of(scratch.items[from..]);
        },
        else => return v.s.?,
    }
}

fn characters(s: []const u8) usize {
    if (!core.utf8) return s.len;
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) i += regex.decode(s, i, true).len;
    return n;
}

/// The byte where character `n`, counted from 0, begins.
fn offset(s: []const u8, n: usize) usize {
    if (!core.utf8) return @min(n, s.len);
    var i: usize = 0;
    var k: usize = 0;
    while (i < s.len and k < n) : (k += 1) i += regex.decode(s, i, true).len;
    return i;
}

/// Add to `scratch` what printf makes of `f` and `args`.
fn format(f: []const u8, args: []Value) void {
    var i: usize = 0;
    var used: usize = 0;
    const need = struct {
        fn next(a: []Value, u: *usize, all: []const u8) *Value {
            if (u.* >= a.len) fatal("not enough arguments to satisfy format string\n\t`{s}'", .{all});
            u.* += 1;
            return &a[u.* - 1];
        }
    }.next;
    while (i < f.len) {
        const e = std.mem.indexOfScalarPos(u8, f, i, '%') orelse f.len;
        put(f[i..e]);
        if (e == f.len) return;
        i = e + 1;
        if (i < f.len and f[i] == '%') {
            put("%");
            i += 1;
            continue;
        }
        var s: float.Spec = .{};
        // "%2$s" names its argument.
        var k = i;
        while (k < f.len and std.ascii.isDigit(f[k])) k += 1;
        var named: ?usize = null;
        if (k > i and k < f.len and f[k] == '$') {
            named = std.fmt.parseInt(usize, f[i..k], 10) catch 0;
            if (named.? == 0 or named.? > args.len) fatal("argument index with `$' must be > 0 and no greater than the number of arguments", .{});
            i = k + 1;
        }
        while (i < f.len) : (i += 1) switch (f[i]) {
            '-' => s.left = true,
            '+' => s.plus = true,
            ' ' => s.space = true,
            '#' => s.alt = true,
            '0' => s.zeros = true,
            '\'' => {},
            else => break,
        };
        if (i < f.len and f[i] == '*') {
            const w = values.toInt(need(args, &used, f).number());
            if (w < 0) s.left = true;
            s.width = @intCast(@min(@abs(w), 1 << 31));
            i += 1;
        } else while (i < f.len and std.ascii.isDigit(f[i])) : (i += 1) s.width = @min(s.width *| 10 +| (f[i] - '0'), 1 << 31);
        if (i < f.len and f[i] == '.') {
            i += 1;
            if (i < f.len and f[i] == '*') {
                const w = values.toInt(need(args, &used, f).number());
                s.precision = if (w < 0) null else @intCast(@min(w, 1 << 31));
                i += 1;
            } else {
                var n: usize = 0;
                while (i < f.len and std.ascii.isDigit(f[i])) : (i += 1) n = @min(n *| 10 +| (f[i] - '0'), 1 << 31);
                s.precision = n;
            }
        }
        while (i < f.len and std.mem.indexOfScalar(u8, "hlLqjzt", f[i]) != null) i += 1;
        if (i >= f.len) {
            put(f[e..]);
            return;
        }
        const c = f[i];
        i += 1;
        if (std.mem.indexOfScalar(u8, "diouxXeEfFgGaAcs", c) == null) {
            put(f[e..i]);
            continue;
        }
        const v = if (named) |n| &args[n - 1] else need(args, &used, f);
        switch (c) {
            's' => {
                const t = string(v.copy());
                defer t.drop();
                var x: []const u8 = t.bytes();
                if (s.precision) |n| x = x[0..offset(x, n)];
                pad(x, s, characters(x));
            },
            'c' => {
                v.settle();
                var b: [4]u8 = undefined;
                var x: []const u8 = "";
                if (v.kind == .number or v.kind == .numeric) {
                    const n = values.toInt(v.n);
                    if (core.utf8 and n >= 0 and n < 0x110000 and !(n >= 0xd800 and n < 0xe000)) {
                        x = b[0 .. std.unicode.utf8Encode(@intCast(n), &b) catch unreachable];
                    } else {
                        b[0] = @truncate(@as(u64, @bitCast(n)));
                        x = b[0..1];
                    }
                } else if (v.s) |t| if (t.len > 0) {
                    x = t.bytes()[0..regex.decode(t.bytes(), 0, core.utf8).len];
                };
                // Nothing gives a NUL.
                if (x.len == 0) x = "\x00";
                pad(x, s, @min(x.len, 1));
            },
            'd', 'i' => integer(v.number(), s, 10, false, true),
            'o' => integer(v.number(), s, 8, false, false),
            'u' => integer(v.number(), s, 10, false, false),
            'x' => integer(v.number(), s, 16, false, false),
            'X' => integer(v.number(), s, 16, true, false),
            else => {
                const n = v.number();
                if (!std.math.isFinite(n)) {
                    strange(n, s);
                    continue;
                }
                s.letter = c;
                float.print(&to_scratch, s, n);
            },
        }
    }
}

fn pad(x: []const u8, s: float.Spec, shown: usize) void {
    const n = s.width -| shown;
    if (!s.left) to_scratch.splat(' ', n);
    put(x);
    if (s.left) to_scratch.splat(' ', n);
}

fn strange(n: f64, s: float.Spec) void {
    const x: []const u8 = if (std.math.isNan(n)) (if (std.math.signbit(n)) "-nan" else "+nan") else if (n < 0) "-inf" else "+inf";
    pad(x, s, x.len);
}

fn integer(n0: f64, s: float.Spec, base: u8, upper: bool, signed: bool) void {
    if (!std.math.isFinite(n0)) return strange(n0, s);
    const n = @trunc(n0);
    if (@abs(n) >= 1.8e19) {
        var x = s;
        x.letter = 'f';
        x.precision = 0;
        return float.print(&to_scratch, x, n);
    }
    var b: [72]u8 = undefined;
    // Without a sign a negative number shows as its two's complement.
    const wraps = !signed and n < 0 and n >= -0x1p63;
    const u: u64 = if (wraps) @bitCast(@as(i64, @intFromFloat(n))) else @intFromFloat(@abs(n));
    const d = switch (base) {
        8 => std.fmt.bufPrint(&b, "{o}", .{u}),
        16 => if (upper) std.fmt.bufPrint(&b, "{X}", .{u}) else std.fmt.bufPrint(&b, "{x}", .{u}),
        else => std.fmt.bufPrint(&b, "{d}", .{u}),
    } catch unreachable;
    var text: []const u8 = d;
    if (s.precision == 0 and u == 0) text = "";
    var front: []const u8 = if (n < 0 and !wraps) "-" else if (signed and s.plus) "+" else if (signed and s.space) " " else "";
    if (s.alt and u != 0) {
        if (base == 16) front = if (upper) "0X" else "0x";
        if (base == 8 and (s.precision orelse 0) <= d.len) front = "0";
    }
    var zeros = (s.precision orelse 0) -| text.len;
    const len = front.len + zeros + text.len;
    if (s.zeros and !s.left and s.precision == null) zeros += s.width -| len;
    const spaces = s.width -| (front.len + zeros + text.len);
    if (!s.left) to_scratch.splat(' ', spaces);
    put(front);
    to_scratch.splat('0', zeros);
    put(text);
    if (s.left) to_scratch.splat(' ', spaces);
}

// ── Expressions ─────────────────────────────────────────────────────────────

fn number(e: *Expr) Leave!f64 {
    const v = try eval(e);
    defer v.drop();
    return v.number();
}

fn truth(e: *Expr) Leave!bool {
    const v = try eval(e);
    defer v.drop();
    return v.truth();
}

/// The key of an array element. A single whole number needs no memory.
const Key = struct {
    small: [24]u8 = undefined,
    s: ?*Str = null,
    len: usize = 0,

    fn of(k: *Key, sub: []const *Expr) Leave!void {
        if (sub.len == 1) {
            const v = try eval(sub[0]);
            if (v.kind == .number) if (values.whole(v.n)) |i| {
                k.len = (std.fmt.bufPrint(&k.small, "{d}", .{i}) catch unreachable).len;
                return;
            };
            k.s = string(v);
            return;
        }
        var parts: [8]*Str = undefined;
        if (sub.len > parts.len) fatal("more than {d} subscripts are not supported", .{parts.len});
        for (sub, parts[0..sub.len]) |e, *p| p.* = string(try eval(e));
        const from = scratch.items.len;
        for (parts[0..sub.len], 0..) |p, i| {
            if (i > 0) put(textOf(.SUBSEP));
            put(p.bytes());
            p.drop();
        }
        k.s = .of(scratch.items[from..]);
        scratch.items.len = from;
    }
    fn text(k: *const Key) []const u8 {
        return if (k.s) |s| s.bytes() else k.small[0..k.len];
    }
    fn drop(k: *const Key) void {
        if (k.s) |s| s.drop();
    }
};

fn load(v: parse.Var) Value {
    if (v.local) return switch (slots[v.i]) {
        .scalar => |*x| settled(x),
        else => fatal("attempt to use array in a scalar context", .{}),
    };
    if (v.i == @intFromEnum(Special.NF)) splitRecord();
    if (prog.globals.items[v.i].array) fatal("attempt to use array `{s}' in a scalar context", .{prog.globals.items[v.i].name});
    return settled(&scalars[v.i]);
}

fn settled(v: *Value) Value {
    v.settle();
    return v.copy();
}

/// Assign `v`, which is taken over.
fn store(to: *Expr, v: Value) Leave!void {
    switch (to.*) {
        .name => |x| {
            if (x.local) {
                switch (slots[x.i]) {
                    .scalar => |*s| {
                        s.drop();
                        s.* = v;
                    },
                    else => fatal("attempt to use array in a scalar context", .{}),
                }
                return;
            }
            if (prog.globals.items[x.i].array) fatal("attempt to use array `{s}' in a scalar context", .{prog.globals.items[x.i].name});
            if (x.i == @intFromEnum(Special.FS) or x.i == @intFromEnum(Special.NF)) splitRecord();
            scalars[x.i].drop();
            scalars[x.i] = v;
            if (x.i < special_count) changed(x.i);
        },
        .elem => |x| {
            var k: Key = .{};
            try k.of(x.sub);
            defer k.drop();
            const e = table(x.array).get(k.text());
            e.drop();
            e.* = v;
        },
        .field => |x| setField(values.toInt(try number(x)), v),
        .group => |x| try store(x, v),
        else => v.drop(),
    }
}

fn arithmetic(op: u8, a: f64, b: f64) f64 {
    return switch (op) {
        '+' => a + b,
        '-' => a - b,
        '*' => a * b,
        '/' => if (b == 0) fatal("division by zero attempted", .{}) else a / b,
        '%' => if (b == 0) fatal("division by zero attempted in `%'", .{}) else @rem(a, b),
        else => power(a, b),
    };
}

fn power(a: f64, b: f64) f64 {
    // Whole exponents by multiplying, which is exact as long as the result is.
    if (values.whole(b)) |n| if (@abs(n) <= 1024) {
        var r: f64 = 1;
        var x = a;
        var k = @abs(n);
        while (k > 0) : (k >>= 1) {
            if (k & 1 == 1) r *= x;
            x *= x;
        }
        return if (n < 0) 1 / r else r;
    };
    return std.math.pow(f64, a, b);
}

/// Like C's strcmp, or as numbers if both are.
fn compareValues(a0: Value, b0: Value) std.math.Order {
    var a = a0;
    var b = b0;
    a.settle();
    b.settle();
    if (a.kind != .string and b.kind != .string) {
        const x = a.number();
        const y = b.number();
        return if (x < y) .lt else if (x > y) .gt else .eq;
    }
    const s = string(a.copy());
    defer s.drop();
    const t = string(b.copy());
    defer t.drop();
    if (icase) return std.ascii.orderIgnoreCase(s.bytes(), t.bytes());
    return std.mem.order(u8, s.bytes(), t.bytes());
}

/// The value of an expression; the caller owns it.
fn eval(e: *Expr) Leave!Value {
    switch (e.*) {
        .num => |n| return .num(n),
        .str => |s| return constant(s),
        .regex => |r| return .boolean(found(written(r), theRecord())),
        .name => |v| return load(v),
        .field => |x| return getField(values.toInt(try number(x))),
        .group => |x| return eval(x),
        .elem => |x| {
            var k: Key = .{};
            try k.of(x.sub);
            defer k.drop();
            return settled(table(x.array).get(k.text()));
        },
        .assign => |x| return assignTo(x.op, x.to, x.value),
        .cond => |x| return eval(if (try truth(x.test_)) x.yes else x.no),
        .both => |x| return .boolean(try truth(x[0]) and try truth(x[1])),
        .either => |x| return .boolean(try truth(x[0]) or try truth(x[1])),
        .not => |x| return .boolean(!try truth(x)),
        .neg => |x| return .num(-try number(x)),
        .plus => |x| return .num(try number(x)),
        .math => |x| {
            const a = try number(x.a);
            return .num(arithmetic(x.op, a, try number(x.b)));
        },
        .compare => |x| {
            const a = try eval(x.a);
            defer a.drop();
            const b = try eval(x.b);
            defer b.drop();
            const o = compareValues(a, b);
            return .boolean(switch (x.op) {
                .lt => o == .lt,
                .le => o != .gt,
                .eq => o == .eq,
                .ne => o != .eq,
                .ge => o != .lt,
                else => o == .gt,
            });
        },
        .match => |x| {
            const t = string(try eval(x.text));
            defer t.drop();
            const re = try patternOf(x.re);
            return .boolean(found(re, t.bytes()) != x.not);
        },
        .in => |x| {
            var k: Key = .{};
            try k.of(x.sub);
            defer k.drop();
            return .boolean(table(x.array).find(k.text()) != null);
        },
        .concat => return concat(e),
        .step => |x| {
            const old = try number(x.of);
            try store(x.of, .num(old + x.by));
            return .num(if (x.before) old + x.by else old);
        },
        .call => |x| return call(x.func, x.args),
        .builtin => |x| return builtin(x.id, x.args),
        .getline => return getline(e),
        .list => fatal("a list of expressions is no value", .{}),
    }
}

/// Texts of the program are made into strings once.
var constants: std.AutoHashMapUnmanaged(usize, *Str) = .empty;

fn constant(s: []const u8) Value {
    if (s.len == 0) return .text("");
    const c = constants.getOrPut(core.arena, @intFromPtr(s.ptr)) catch core.oom();
    if (!c.found_existing) c.value_ptr.* = .of(s);
    return .str(c.value_ptr.*.ref());
}

/// "a b c d" is joined in one go.
fn concat(e: *Expr) Leave!Value {
    var parts: [16]*Expr = undefined;
    var n: usize = 0;
    var x = e;
    while (x.* == .concat and n < parts.len - 1) : (n += 1) {
        parts[n] = x.concat[1];
        x = x.concat[0];
    }
    parts[n] = x;
    n += 1;
    var texts: [16]*Str = undefined;
    var len: usize = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        texts[i] = string(try eval(parts[n - 1 - i]));
        len += texts[i].len;
    }
    const r: *Str = .alloc(len);
    len = 0;
    for (texts[0..n]) |t| {
        @memcpy(r.bytes()[len..][0..t.len], t.bytes());
        len += t.len;
        t.drop();
    }
    return .str(r);
}

fn assignTo(op: u8, to: *Expr, from: *Expr) Leave!Value {
    if (op != '=') {
        // The right side first, as it may change the left.
        const b = try number(from);
        const a = try number(to);
        const v: Value = .num(arithmetic(op, a, b));
        try store(to, v);
        return v;
    }
    // "s = s x" grows s in place when nothing else holds it.
    if (from.* == .concat and to.* == .name and from.concat[0].* == .name and std.meta.eql(from.concat[0].name, to.name)) {
        const spot: ?*Value = if (!to.name.local) (if (to.name.i >= special_count and !prog.globals.items[to.name.i].array) &scalars[to.name.i] else null) else switch (slots[to.name.i]) {
            .scalar => |*x| x,
            else => null,
        };
        if (spot) |v| if (v.kind == .string and v.s.?.refs == 1) {
            const more = string(try eval(from.concat[1]));
            defer more.drop();
            if (v.kind == .string and v.s.?.refs == 1) {
                v.s = grown(v.s.?, more.bytes());
                return v.copy();
            }
            const t: *Str = .of(more.bytes());
            defer t.drop();
            const old = string(v.copy());
            defer old.drop();
            const r: *Str = .alloc(old.len + t.len);
            @memcpy(r.bytes()[0..old.len], old.bytes());
            @memcpy(r.bytes()[old.len..], t.bytes());
            v.drop();
            v.* = .str(r);
            return v.copy();
        };
    }
    var v = try eval(from);
    v.settle();
    try store(to, v.copy());
    return v;
}

fn grown(s: *Str, more: []const u8) *Str {
    const len = s.len + more.len;
    if (s.room >= len) {
        const from = s.len;
        s.len = len;
        @memcpy(s.bytes()[from..], more);
        return s;
    }
    // Room for half as much again, so that growing piece by piece stays cheap.
    const r: *Str = .withRoom(len, len + len / 2);
    @memcpy(r.bytes()[0..s.len], s.bytes());
    @memcpy(r.bytes()[s.len..], more);
    s.drop();
    return r;
}

fn call(i: u32, args: []const *Expr) Leave!Value {
    const f = &prog.functions.items[i];
    if (args.len > f.params) fatal("function `{s}' called with more arguments than declared", .{f.name});
    if (stack_base -% @frameAddress() > stack_limit) fatal("function calls are nested too deeply", .{});
    const mine = gpa.alloc(Slot, f.params) catch core.oom();
    for (mine, f.arrays, 0..) |*s, is_array, k| {
        if (is_array) {
            if (k < args.len) {
                if (args[k].* != .name) fatal("function `{s}': argument {d} is not an array", .{ f.name, k + 1 });
                s.* = .{ .array = table(args[k].name) };
            } else {
                const a = gpa.create(Array) catch core.oom();
                a.* = .{};
                s.* = .{ .own = a };
            }
        } else s.* = .{ .scalar = if (k < args.len) try eval(args[k]) else .{} };
    }
    const saved = slots;
    slots = mine;
    const before = result;
    result = .{};
    defer {
        for (mine) |s| switch (s) {
            .scalar => |v| v.drop(),
            .own => |a| {
                a.deinit();
                gpa.destroy(a);
            },
            .array => {},
        };
        gpa.free(mine);
        slots = saved;
        result = before;
    }
    _ = try block(f.body.?);
    return result;
}

// ── Statements ──────────────────────────────────────────────────────────────

fn block(list: []const Stmt) Leave!Flow {
    for (list) |*s| {
        const f = try exec(s);
        if (f != .on) return f;
    }
    return .on;
}

fn exec(s: *const Stmt) Leave!Flow {
    switch (s.*) {
        .expr => |e| (try eval(e)).drop(),
        .print => |x| try print(x),
        .block => |b| return block(b),
        .if_ => |x| {
            if (try truth(x.test_)) return exec(x.yes);
            if (x.no) |n| return exec(n);
        },
        .while_ => |x| while (try truth(x.test_)) switch (try exec(x.body)) {
            .break_ => break,
            .return_ => return .return_,
            else => {},
        },
        .do => |x| while (true) {
            switch (try exec(x.body)) {
                .break_ => break,
                .return_ => return .return_,
                else => {},
            }
            if (!try truth(x.test_)) break;
        },
        .for_ => |x| {
            if (x.init) |i| _ = try exec(i);
            while (x.test_ == null or try truth(x.test_.?)) {
                switch (try exec(x.body)) {
                    .break_ => break,
                    .return_ => return .return_,
                    else => {},
                }
                if (x.step) |i| _ = try exec(i);
            }
        },
        .for_in => |x| {
            const a = table(x.array);
            const keys = a.keys();
            if (tables[@intFromEnum(Special.PROCINFO)].find("sorted_in")) |how| sortKeys(a, keys, how.*);
            defer {
                for (keys) |k| k.drop();
                gpa.free(keys);
            }
            for (keys) |k| {
                try store(x.key, .{ .kind = .input, .s = k.ref() });
                switch (try exec(x.body)) {
                    .break_ => break,
                    .return_ => return .return_,
                    else => {},
                }
            }
        },
        .switch_ => |x| {
            const v = try eval(x.value);
            defer v.drop();
            var start: ?usize = null;
            for (x.cases, 0..) |c, i| {
                const e = c.value orelse continue;
                const hit = if (e.* == .regex) hit: {
                    const t = string(v.copy());
                    defer t.drop();
                    break :hit found(written(e.regex), t.bytes());
                } else hit: {
                    const w = try eval(e);
                    defer w.drop();
                    break :hit compareValues(v, w) == .eq;
                };
                if (hit) {
                    start = i;
                    break;
                }
            }
            if (start == null) for (x.cases, 0..) |c, i| if (c.value == null) {
                start = i;
            };
            if (start) |i| for (x.cases[i..]) |c| switch (try block(c.body)) {
                .on => {},
                .break_ => break,
                else => |f| return f,
            };
        },
        .delete => |x| {
            const a = table(x.array);
            if (x.sub) |sub| {
                var k: Key = .{};
                try k.of(sub);
                defer k.drop();
                a.delete(k.text());
            } else a.clear();
        },
        .break_ => return .break_,
        .continue_ => return .continue_,
        .next => return if (in_end) fatal("`next' cannot be called from an END rule", .{}) else error.Next,
        .nextfile => return if (in_end) fatal("`nextfile' cannot be called from an END rule", .{}) else error.NextFile,
        .exit => |e| {
            if (e) |x| exit_status = @truncate(@as(u64, @bitCast(values.toInt(try number(x)))));
            return error.Exit;
        },
        .return_ => |e| {
            if (e) |x| {
                const v = try eval(x);
                result.drop();
                result = v;
            }
            return .return_;
        },
    }
    return .on;
}

fn print(x: @FieldType(Stmt, "print")) Leave!void {
    var few: [16]Value = undefined;
    const args = if (x.args.len <= few.len) few[0..x.args.len] else gpa.alloc(Value, x.args.len) catch core.oom();
    defer if (x.args.len > few.len) gpa.free(args);
    for (x.args, args) |e, *v| v.* = try eval(e);
    defer for (args) |v| v.drop();
    var o = core.out;
    var name: ?*Str = null;
    if (x.target) |t| {
        name = string(try eval(t));
        o = sinkFor(x.to, name.?.bytes());
    }
    defer if (name) |n| n.drop();
    if (x.format) {
        const f = string(args[0].copy());
        defer f.drop();
        scratch.clearRetainingCapacity();
        format(f.bytes(), args[1..]);
        o.write(scratch.items);
    } else {
        if (args.len == 0) o.write(theRecord());
        for (args, 0..) |v, i| {
            if (i > 0) o.write(textOf(.OFS));
            switch (v.kind) {
                .none => {},
                .number => {
                    scratch.clearRetainingCapacity();
                    putNumber(v.n, .OFMT);
                    o.write(scratch.items);
                },
                else => o.write(v.s.?.bytes()),
            }
        }
        o.write(textOf(.ORS));
    }
    if (core.out.failed()) return error.Exit;
}

// ── Built-in functions ──────────────────────────────────────────────────────

var seed: f64 = 0;
var random: std.Random.DefaultPrng = .init(0);

fn textArg(args: []const *Expr, i: usize) Leave!*Str {
    return string(try eval(args[i]));
}

fn builtin(id: parse.Builtin, args: []const *Expr) Leave!Value {
    switch (id) {
        .length => {
            if (args.len == 0) return .num(@floatFromInt(characters(theRecord())));
            if (args[0].* == .name) {
                const v = args[0].name;
                const is_array = if (v.local) slots[v.i] != .scalar else prog.globals.items[v.i].array;
                if (is_array) return .num(@floatFromInt(table(v).count));
            }
            const s = try textArg(args, 0);
            defer s.drop();
            return .num(@floatFromInt(characters(s.bytes())));
        },
        .substr => {
            const s = try textArg(args, 0);
            defer s.drop();
            const from = @trunc(try number(args[1]));
            const len = if (args.len > 2) @trunc(try number(args[2])) else std.math.inf(f64);
            if (std.math.isNan(from) or std.math.isNan(len)) return .text("");
            const b = s.bytes();
            const n: f64 = @floatFromInt(if (core.utf8) characters(b) else b.len);
            const first = @max(from, 1);
            // A start before the text counts as its start and does not cost any length.
            const end = @min(first + len, n + 1);
            if (!(first < end)) return .text("");
            const x = offset(b, @intFromFloat(first - 1));
            const y = x + offset(b[x..], @intFromFloat(end - first));
            return .text(b[x..y]);
        },
        .index => {
            const s = try textArg(args, 0);
            defer s.drop();
            const t = try textArg(args, 1);
            defer t.drop();
            const k = (if (icase) indexNoCase(s.bytes(), t.bytes()) else std.mem.indexOf(u8, s.bytes(), t.bytes())) orelse return .num(0);
            return .num(@floatFromInt(characters(s.bytes()[0..k]) + 1));
        },
        .split, .patsplit => return split(id, args),
        .sub, .gsub => return substitute(id == .gsub, args),
        .gensub => return gensub(args),
        .match => {
            const s = try textArg(args, 0);
            defer s.drop();
            const re = try patternOf(args[1]);
            var caps: [32]?regex.Span = undefined;
            const want = caps[0..if (args.len > 2) @min(re.groups + 1, caps.len) else 1];
            const b = s.bytes();
            const hit = re.search(b, 0, want);
            if (args.len > 2) {
                const a = table(args[2].name);
                a.clear();
                if (hit) for (want, 0..) |c, i| if (c) |x| {
                    var k: [40]u8 = undefined;
                    a.get(std.fmt.bufPrint(&k, "{d}", .{i}) catch unreachable).* = .input(b[x.start..x.end]);
                    const sep = textOf(.SUBSEP);
                    if (sep.len <= 8) {
                        a.get(std.fmt.bufPrint(&k, "{d}{s}start", .{ i, sep }) catch unreachable).* = .num(@floatFromInt(characters(b[0..x.start]) + 1));
                        a.get(std.fmt.bufPrint(&k, "{d}{s}length", .{ i, sep }) catch unreachable).* = .num(@floatFromInt(characters(b[x.start..x.end])));
                    }
                };
            }
            const start: f64 = if (hit) @floatFromInt(characters(b[0..want[0].?.start]) + 1) else 0;
            setNumber(.RSTART, start);
            setNumber(.RLENGTH, if (hit) @floatFromInt(characters(b[want[0].?.start..want[0].?.end])) else -1);
            return .num(start);
        },
        .sprintf => {
            const l = gpa.alloc(Value, args.len) catch core.oom();
            defer gpa.free(l);
            for (args, l) |e, *v| v.* = try eval(e);
            defer for (l) |v| v.drop();
            const f = string(l[0].copy());
            defer f.drop();
            scratch.clearRetainingCapacity();
            format(f.bytes(), l[1..]);
            return .text(scratch.items);
        },
        .sin => return .num(@sin(try number(args[0]))),
        .cos => return .num(@cos(try number(args[0]))),
        .exp => return .num(@exp(try number(args[0]))),
        .sqrt => {
            const n = try number(args[0]);
            return .num(if (n < 0) -std.math.nan(f64) else @sqrt(n));
        },
        .log => {
            const n = try number(args[0]);
            return .num(if (n < 0) -std.math.nan(f64) else @log(n));
        },
        .atan2 => {
            const y = try number(args[0]);
            return .num(std.math.atan2(y, try number(args[1])));
        },
        .int => return .num(@trunc(try number(args[0]))),
        .rand => return .num(random.random().float(f64)),
        .srand => {
            const old = seed;
            seed = if (args.len > 0) try number(args[0]) else @floatFromInt(sys.now(.real).sec);
            random = .init(@bitCast(seed));
            return .num(old);
        },
        .tolower, .toupper => {
            const s = try textArg(args, 0);
            defer s.drop();
            const b = s.bytes();
            const from = scratch.items.len;
            defer scratch.items.len = from;
            var i: usize = 0;
            while (i < b.len) {
                const c = regex.decode(b, i, core.utf8);
                const n = if (id == .toupper) regex.upper(c.c) else regex.lowerOf(c.c);
                if (n == c.c or (!core.utf8 and c.c >= 128)) {
                    put(b[i..][0..c.len]);
                } else {
                    var x: [4]u8 = undefined;
                    put(x[0 .. std.unicode.utf8Encode(@intCast(n), &x) catch unreachable]);
                }
                i += c.len;
            }
            return .text(scratch.items[from..]);
        },
        .system => {
            if (sandbox) fatal("`system' function not allowed in sandbox mode", .{});
            const s = try textArg(args, 0);
            defer s.drop();
            flushAll();
            const pid = sys.fork() catch |e| fatal("system: {s}", .{core.errno.message(e)});
            if (pid == 0) shell(s.bytes());
            return .num(waitFor(pid));
        },
        .close => {
            const s = try textArg(args, 0);
            defer s.drop();
            return .num(close(s.bytes()));
        },
        .fflush => {
            if (args.len == 0) {
                flushAll();
                return .num(0);
            }
            const s = try textArg(args, 0);
            defer s.drop();
            if (s.len == 0) flushAll() else if (sinks.get(s.bytes())) |x| x.out.flush() else if (std.mem.eql(u8, s.bytes(), "/dev/stdout")) core.out.flush() else return .num(-1);
            return .num(0);
        },
        .systime => return .num(@floatFromInt(sys.now(.real).sec)),
        .strftime => {
            const f: *Str = if (args.len > 0) try textArg(args, 0) else .of("%a %b %e %H:%M:%S %Z %Y");
            defer f.drop();
            const t: sys.Time = .{ .sec = if (args.len > 1) values.toInt(try number(args[1])) else sys.now(.real).sec, .nsec = 0 };
            const utc = args.len > 2 and try truth(args[2]);
            if (!core.time.inRange(t.sec)) return .text("");
            const zone: core.time.Zone = if (utc) .utc else .local();
            scratch.clearRetainingCapacity();
            core.time.strftime(&to_scratch, f.bytes(), zone.tm(t));
            return .text(scratch.items);
        },
        .mktime => {
            const s = try textArg(args, 0);
            defer s.drop();
            const utc = args.len > 1 and try truth(args[1]);
            var n: [7]i64 = .{ 0, 0, 0, 0, 0, 0, -1 };
            var it = std.mem.tokenizeAny(u8, s.bytes(), " \t\n");
            var k: usize = 0;
            while (it.next()) |w| : (k += 1) {
                if (k == n.len) break;
                n[k] = std.fmt.parseInt(i32, w, 10) catch return .num(-1);
            }
            if (k < 6) return .num(-1);
            // Months and all below may be out of range and carry over.
            const month = n[1] - 1;
            const year = n[0] + @divFloor(month, 12);
            const days = core.time.daysFromCivil(year, @intCast(@mod(month, 12) + 1), 1) + n[2] - 1;
            const wall = days * 86400 + n[3] * 3600 + n[4] * 60 + n[5];
            const zone: core.time.Zone = if (utc) .utc else .local();
            return .num(@floatFromInt(zone.toUnix(wall) orelse wall - zone.at(wall).off));
        },
        .@"and", .@"or", .xor => {
            var r: u64 = 0;
            for (args, 0..) |a, i| {
                const x = bits(try number(a));
                r = if (i == 0) x else switch (id) {
                    .@"and" => r & x,
                    .@"or" => r | x,
                    else => r ^ x,
                };
            }
            return .num(@floatFromInt(r));
        },
        .lshift, .rshift => {
            const a = bits(try number(args[0]));
            const n = bits(try number(args[1]));
            if (n > 63) return .num(0);
            return .num(@floatFromInt(if (id == .lshift) a << @intCast(n) else a >> @intCast(n)));
        },
        // As many bits as a number holds exactly.
        .compl => return .num(@floatFromInt(~bits(try number(args[0])) & ((1 << 53) - 1))),
        .strtonum => {
            const v = try eval(args[0]);
            defer v.drop();
            if (v.kind == .number or v.kind == .numeric) return .num(v.n);
            const s = if (v.s) |x| std.mem.trimStart(u8, x.bytes(), " \t\n") else "";
            const neg = s.len > 0 and s[0] == '-';
            const d = if (s.len > 0 and (s[0] == '-' or s[0] == '+')) s[1..] else s;
            const base: u8 = if (d.len > 2 and d[0] == '0' and (d[1] | 0x20) == 'x') 16 else if (d.len > 1 and d[0] == '0' and std.mem.indexOfAny(u8, d, "89.eE") == null) 8 else 10;
            if (base == 10) return .num(values.toNumber(s));
            var n: f64 = 0;
            for (d[if (base == 16) 2 else 1..]) |c| n = n * @as(f64, @floatFromInt(base)) + @as(f64, @floatFromInt(std.fmt.charToDigit(c, base) catch break));
            return .num(if (neg) -n else n);
        },
        .asort, .asorti => return sortArray(id == .asorti, args),
        .typeof => {
            if (args[0].* == .name) {
                const v = args[0].name;
                if (if (v.local) slots[v.i] != .scalar else prog.globals.items[v.i].array) return .text("array");
            }
            var v = try eval(args[0]);
            defer v.drop();
            v.settle();
            return .text(switch (v.kind) {
                .none => if (args[0].* == .field) "unassigned" else "untyped",
                .number => "number",
                .numeric => "strnum",
                else => "string",
            });
        },
        .isarray => {
            if (args[0].* != .name) return .num(0);
            const v = args[0].name;
            return .boolean(if (v.local) slots[v.i] != .scalar else prog.globals.items[v.i].array);
        },
    }
}

fn indexNoCase(s: []const u8, t: []const u8) ?usize {
    if (t.len > s.len) return null;
    for (0..s.len - t.len + 1) |i| if (std.ascii.eqlIgnoreCase(s[i..][0..t.len], t)) return i;
    return null;
}

fn bits(n: f64) u64 {
    if (n < 0) fatal("negative values are not allowed for bitwise functions", .{});
    return std.math.lossyCast(u64, n);
}

fn split(id: parse.Builtin, args: []const *Expr) Leave!Value {
    const s = try textArg(args, 0);
    defer s.drop();
    const Into = struct {
        a: *Array,
        seps: ?*Array,
        n: usize = 0,
        fn add(x: *@This(), part: []const u8, sep: []const u8) void {
            x.n += 1;
            var b: [24]u8 = undefined;
            const k = std.fmt.bufPrint(&b, "{d}", .{x.n}) catch unreachable;
            x.a.get(k).* = .input(part);
            if (x.seps) |t| if (sep.len > 0) {
                t.get(k).* = .text(sep);
            };
        }
    };
    // The pattern is taken before the array is cleared: it may come from it.
    var sep: Separator = .{};
    var piece: ?*regex.Regex = null;
    if (id == .patsplit) {
        piece = if (args.len > 2) try patternOf(args[2]) else dynamic(textOf(.FPAT));
    } else if (args.len > 2) {
        if (args[2].* == .regex) {
            sep.kind = .regex;
            sep.re = written(args[2].regex);
        } else {
            const t = try textArg(args, 2);
            defer t.drop();
            sep.learn(t.bytes());
        }
    } else sep.learn(textOf(.FS));
    var into: Into = .{ .a = table(args[1].name), .seps = if (args.len > 3) table(args[3].name) else null };
    into.a.clear();
    if (into.seps) |t| t.clear();
    if (piece) |re| {
        const b = s.bytes();
        var i: usize = 0;
        var caps: [1]?regex.Span = undefined;
        while (i < b.len and re.search(b, i, &caps)) {
            const m = caps[0].?;
            if (m.end > m.start) into.add(b[m.start..m.end], "");
            i = if (m.end > m.start) m.end else m.end + 1;
        }
    } else splitBy(&sep, s.bytes(), false, &into, Into.add);
    return .num(@floatFromInt(into.n));
}

/// Where a sub or gsub without a third argument puts its result.
var whole_record: Expr = .{ .num = 0 };
var record_target: Expr = .{ .field = &whole_record };

fn substitute(all: bool, args: []const *Expr) Leave!Value {
    const re = try patternOf(args[0]);
    const with = try textArg(args, 1);
    defer with.drop();
    const target = if (args.len > 2) args[2] else &record_target;
    const s = string(try eval(target));
    defer s.drop();
    const b = s.bytes();
    // Most lines do not match.
    if (!found(re, b)) return .num(0);
    scratch.clearRetainingCapacity();
    const n = replace(re, b, with.bytes(), if (all) null else 1, false);
    if (n > 0) try store(target, .text(scratch.items));
    return .num(@floatFromInt(n));
}

/// Add `b` to `scratch` with matches replaced: match number `only`, or all. In gensub
/// `\\1` stands for a group.
fn replace(re: *regex.Regex, b: []const u8, with: []const u8, only: ?usize, groups: bool) usize {
    const plain = std.mem.indexOfAny(u8, with, "\\&") == null;
    var caps: [10]?regex.Span = undefined;
    const want = caps[0..if (groups and !plain) @min(re.groups + 1, caps.len) else 1];
    var seen: usize = 0;
    var n: usize = 0;
    var done: usize = 0;
    var i: usize = 0;
    var last: ?usize = null;
    while (i <= b.len and re.search(b, i, want)) {
        const m = want[0].?;
        const empty = m.end == m.start;
        if (!(empty and last != null and last.? == m.start)) {
            seen += 1;
            if (only == null or only.? == seen) {
                n += 1;
                put(b[done..m.start]);
                if (plain) put(with) else replacement(with, b, want, groups);
                done = m.end;
                if (only != null) break;
            }
        }
        last = m.end;
        i = m.end;
        if (empty) {
            if (i >= b.len) break;
            i += regex.decode(b, i, core.utf8).len;
        }
    }
    put(b[done..]);
    return n;
}

fn replacement(with: []const u8, b: []const u8, caps: []const ?regex.Span, groups: bool) void {
    var i: usize = 0;
    while (i < with.len) : (i += 1) {
        const c = with[i];
        if (c == '&') {
            put(b[caps[0].?.start..caps[0].?.end]);
        } else if (c == '\\' and i + 1 < with.len) {
            const x = with[i + 1];
            if (groups and std.ascii.isDigit(x)) {
                if (x - '0' < caps.len) if (caps[x - '0']) |g| put(b[g.start..g.end]);
                i += 1;
            } else if (x == '&' or x == '\\') {
                // "\\&" is an ampersand, "\\\\&" a backslash and the match.
                put(with[i + 1 ..][0..1]);
                i += 1;
            } else put("\\");
        } else put(with[i..][0..1]);
    }
}

fn gensub(args: []const *Expr) Leave!Value {
    const re = try patternOf(args[0]);
    const with = try textArg(args, 1);
    defer with.drop();
    var how = try eval(args[2]);
    defer how.drop();
    how.settle();
    const all = how.kind == .string and how.s.?.len > 0 and (how.s.?.bytes()[0] | 0x20) == 'g';
    const n = values.toInt(how.number());
    const s = if (args.len > 3) try textArg(args, 3) else blk: {
        _ = theRecord();
        break :blk record.ref();
    };
    defer s.drop();
    scratch.clearRetainingCapacity();
    _ = replace(re, s.bytes(), with.bytes(), if (all) null else @intCast(@max(n, 1)), true);
    return .text(scratch.items);
}

// ── Sorting ─────────────────────────────────────────────────────────────────

/// Numbers before text, numbers by value.
fn valueOrder(a: Value, b: Value) std.math.Order {
    var x = a;
    var y = b;
    x.settle();
    y.settle();
    const xs = x.kind == .string;
    const ys = y.kind == .string;
    if (xs != ys) return if (ys) .lt else .gt;
    return compareValues(x, y);
}

const Item = struct { key: *Str, value: Value };

fn sortKeys(a: *Array, keys: []*Str, how: Value) void {
    const t = string(how.copy());
    defer t.drop();
    const s = t.bytes();
    const Order = struct { a: *Array, value: bool, numeric: bool, text: bool, down: bool };
    if (!std.mem.startsWith(u8, s, "@") or std.mem.eql(u8, s, "@unsorted")) return;
    const has = struct {
        fn f(x: []const u8, y: []const u8) bool {
            return std.mem.indexOf(u8, x, y) != null;
        }
    }.f;
    const o: Order = .{ .a = a, .value = has(s, "@val"), .numeric = has(s, "_num"), .text = has(s, "_str"), .down = has(s, "_desc") };
    std.mem.sort(*Str, keys, o, struct {
        fn less(x: Order, p: *Str, q: *Str) bool {
            const l = if (x.down) q else p;
            const r = if (x.down) p else q;
            const by_key = std.mem.order(u8, l.bytes(), r.bytes());
            if (!x.value) {
                if (x.text) return by_key == .lt;
                const m = values.toNumber(l.bytes());
                const n = values.toNumber(r.bytes());
                return m < n or (m == n and by_key == .lt);
            }
            const v = x.a.find(l.bytes()).?.*;
            const w = x.a.find(r.bytes()).?.*;
            if (x.numeric) {
                const m = v.number();
                const n = w.number();
                return m < n or (m == n and by_key == .lt);
            }
            const c = if (x.text) blk: {
                const g = string(v.copy());
                defer g.drop();
                const h = string(w.copy());
                defer h.drop();
                break :blk std.mem.order(u8, g.bytes(), h.bytes());
            } else valueOrder(v, w);
            return c == .lt or (c == .eq and by_key == .lt);
        }
    }.less);
}

fn sortArray(by_key: bool, args: []const *Expr) Leave!Value {
    const a = table(args[0].name);
    const to = if (args.len > 1) table(args[1].name) else a;
    const keys = a.keys();
    defer gpa.free(keys);
    if (args.len > 2) {
        const how = try eval(args[2]);
        defer how.drop();
        sortKeys(a, keys, how);
    } else if (by_key) {
        sortKeys(a, keys, constant("@ind_str_asc"));
    } else sortKeys(a, keys, constant("@val_type_asc"));
    const items = gpa.alloc(Value, keys.len) catch core.oom();
    defer gpa.free(items);
    for (keys, items) |k, *v| {
        v.* = if (by_key) .str(k.ref()) else a.find(k.bytes()).?.copy();
        k.drop();
    }
    to.clear();
    var b: [24]u8 = undefined;
    for (items, 1..) |v, i| to.get(std.fmt.bufPrint(&b, "{d}", .{i}) catch unreachable).* = v;
    return .num(@floatFromInt(items.len));
}
