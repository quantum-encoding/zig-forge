//! zjq - transform JSON with programs in jq's language.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const out = core.out;
const val = @import("value.zig");
const json = @import("json.zig");
const parse = @import("parse.zig");
const eval = @import("eval.zig");
const lib = @import("lib.zig");
const Value = val.Value;
const gpa = val.gpa;

pub const std_options = core.std_options;

const help =
    \\Usage: zjq [OPTION]... FILTER [FILE]...
    \\       zjq [OPTION]... --args FILTER [STRING]...
    \\       zjq [OPTION]... --jsonargs FILTER [JSON]...
    \\Apply FILTER, a program in jq's language, to each JSON value in the FILEs or
    \\standard input, and print the results as JSON.
    \\
    \\Input:
    \\  -n, --null-input           run FILTER once, with null
    \\  -R, --raw-input            each line is a string, not JSON
    \\  -s, --slurp                read all input into one array, or with -R one string
    \\      --stream               give paths and leaves instead of whole values
    \\      --stream-errors        as --stream, with syntax errors as values
    \\      --seq                  separate texts by RS characters, also in the output
    \\Output:
    \\  -c, --compact-output       one line for each result
    \\  -r, --raw-output           strings without quotes and escapes
    \\      --raw-output0          as -r, with a NUL after each result
    \\  -j, --join-output          as -r, without a newline after each result
    \\  -a, --ascii-output         only ASCII characters
    \\  -S, --sort-keys            keys in order
    \\  -C, --color-output         in color, also when not to a terminal
    \\  -M, --monochrome-output    not in color
    \\      --tab                  indent with tabs
    \\      --indent N             indent by N spaces, up to 7
    \\      --unbuffered           write each result at once
    \\Program:
    \\  -f, --from-file            FILTER is the name of a file with the program
    \\  -L DIR                     look for modules in DIR
    \\      --arg NAME VALUE       $NAME is the string VALUE
    \\      --argjson NAME JSON    $NAME is the value JSON
    \\      --slurpfile NAME FILE  $NAME is an array of the values in FILE
    \\      --rawfile NAME FILE    $NAME is the text of FILE
    \\      --args                 what follows are strings, in $ARGS.positional
    \\      --jsonargs             what follows are JSON values, in $ARGS.positional
    \\  -e, --exit-status          the last result decides the exit status
    \\  -h, --help                 display this help and exit
    \\  -V, --version              output version information and exit
    \\
    \\Exit status: 5 after an error in a program or in JSON, 3 if FILTER cannot be
    \\understood, 2 if a file cannot be read or options are wrong. With -e also 1 if
    \\the last result is false or null, and 4 if there is none.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zjq", help, run);
}

var files: []const []const u8 = &.{};
var next_file: usize = 0;
var reader: ?json.Reader = null;
var raw = false;
var slurp = false;
var slurped = false;
var seq = false;
var stream = false;
var stream_errors = false;
var status: u8 = 0;
var stopped = false;

const Option = enum {
    @"null-input",
    @"raw-input",
    slurp,
    @"compact-output",
    @"raw-output",
    @"raw-output0",
    @"join-output",
    @"ascii-output",
    @"sort-keys",
    @"color-output",
    @"monochrome-output",
    tab,
    indent,
    unbuffered,
    stream,
    @"stream-errors",
    seq,
    @"from-file",
    arg,
    argjson,
    slurpfile,
    rawfile,
    argfile,
    args,
    jsonargs,
    @"exit-status",
    version,
    help,
    @"build-configuration",
};

fn shortOption(c: u8) ?Option {
    return switch (c) {
        'n' => .@"null-input",
        'R' => .@"raw-input",
        's' => .slurp,
        'c' => .@"compact-output",
        'r' => .@"raw-output",
        'j' => .@"join-output",
        'a' => .@"ascii-output",
        'S' => .@"sort-keys",
        'C' => .@"color-output",
        'M' => .@"monochrome-output",
        'f' => .@"from-file",
        'e' => .@"exit-status",
        'V' => .version,
        'h' => .help,
        else => null,
    };
}

const State = struct {
    null_input: bool = false,
    raw_out: bool = false,
    end: []const u8 = "\n",
    nul: bool = false,
    style: json.Style = .{ .indent = 2 },
    color: ?bool = null,
    unbuffered: bool = false,
    from_file: bool = false,
    exit_status: bool = false,
    filter: ?[]const u8 = null,
    rest: enum { files, strings, values } = .files,
};

fn run(args: []const []const u8) u8 {
    core.write_error_status = 2;
    var o: State = .{};
    const named = val.Obj.make();
    const positional = val.Arr.make();
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    var i: usize = 0;
    var plain = false;
    while (i < args.len) {
        const a = args[i];
        i += 1;
        // A filter such as -1 or -(.a) is no option.
        const minus = o.filter == null and a.len > 1 and a[1] != '-' and !std.ascii.isAlphabetic(a[1]);
        if (plain or a.len < 2 or a[0] != '-' or minus) {
            if (o.filter == null) {
                o.filter = a;
            } else switch (o.rest) {
                .files => names.append(core.arena, a) catch core.oom(),
                .strings => positional.push(text(a)),
                .values => positional.push(value(a, "--jsonargs")),
            }
            continue;
        }
        if (std.mem.eql(u8, a, "--")) {
            plain = true;
            continue;
        }
        if (a[1] == '-') {
            const x = std.meta.stringToEnum(Option, a[2..]) orelse core.usageErr(2, "Unknown option: {s}", .{a});
            const need: usize = switch (x) {
                .indent => 1,
                .arg, .argjson, .slurpfile, .rawfile, .argfile => 2,
                else => 0,
            };
            if (args.len - i < need) core.usageErr(2, "{s} takes {s}", .{ a, if (need == 1) "one parameter" else "two parameters" });
            option(&o, x, args[i..][0..need], named);
            i += need;
            continue;
        }
        if (a[1] == 'L') {
            var dir = a[2..];
            if (dir.len == 0) {
                if (i == args.len) core.usageErr(2, "-L takes a parameter: (e.g. -L /search/path or -L/search/path)", .{});
                dir = args[i];
                i += 1;
            }
            parse.libraries.append(core.arena, dir) catch core.oom();
            continue;
        }
        for (a[1..]) |c| option(&o, shortOption(c) orelse core.usageErr(2, "Unknown option: {s}", .{a}), &.{}, named);
    }
    // Alone at a terminal it would wait for something to be typed.
    const filter = o.filter orelse if (args.len > 0 or !sys.isatty(0) or !sys.isatty(1)) "." else core.usageErr(2, "missing filter", .{});
    if (parse.libraries.items.len == 0) for ([_][]const u8{ "~/.jq", "$ORIGIN/../lib/jq", "$ORIGIN/../lib" }) |d| {
        if (d[0] == '~') if (core.getenv("HOME")) |h|
            parse.libraries.append(core.arena, core.join(h, d[2..])) catch core.oom();
    };
    files = names.items;

    const all = val.Obj.make();
    all.set("positional", .{ .arr = positional });
    all.set("named", .{ .obj = named });
    parse.globals.put(core.arena, "ARGS", .{ .obj = all }) catch core.oom();
    // Later ones of the same name do not count, as in the reference.
    for (named.entries.items) |e| parse.globals.put(core.arena, e.key.?.s(), e.value) catch core.oom();

    const source = if (o.from_file) core.input.readFile(filter) catch |e| core.dieErr(2, e, "Could not open {s}", .{filter}) else filter;
    const program = blk: {
        var p: parse.Parser = .{ .s = source, .folder = if (o.from_file) core.fs.dirName(filter) else "." };
        break :blk p.program() catch return 3;
    };

    if (o.color orelse (sys.isatty(1) and !noColor())) o.style.colors = colors();
    lib.input_line = &lineNumber;
    var m: eval.Machine = .{ .next_input = &nextInput };
    var last: ?bool = null;
    while (!stopped and !out.failed()) {
        const in: Value = if (o.null_input) .null else (nextInput() catch {
            report();
            break;
        }) orelse break;
        m.start(program, in);
        while (m.next() catch blk: {
            if (lib.halt) |code| return code;
            report();
            status = 5;
            break :blk null;
        }) |v| {
            defer v.drop();
            last = v.truthy();
            if (seq) out.byte(0x1e);
            if (o.raw_out and v == .str) {
                if (o.style.ascii) {
                    // Only the quotes go.
                    json.writeString(&out.w, v.str.s(), true) catch {};
                } else out.write(v.str.s());
                if (o.nul and std.mem.indexOfScalar(u8, v.str.s(), 0) != null) {
                    core.warn("error (at {s}): Cannot dump a string containing NUL with --raw-output0 option", .{where()});
                    status = 5;
                    continue;
                }
            } else json.write(&out.w, v, o.style) catch {};
            if (o.nul) out.byte(0) else out.write(o.end);
            if (o.unbuffered) out.flush();
            if (out.failed()) break;
        }
        if (o.null_input) break;
    }
    if (status != 0) return status;
    if (!o.exit_status) return 0;
    return if (last) |x| @intFromBool(!x) else 4;
}

fn option(o: *State, x: Option, a: []const []const u8, named: *val.Obj) void {
    switch (x) {
        .@"null-input" => o.null_input = true,
        .@"raw-input" => raw = true,
        .slurp => slurp = true,
        .@"compact-output" => o.style.indent = 0,
        .@"raw-output" => o.raw_out = true,
        .@"raw-output0" => {
            o.raw_out = true;
            o.nul = true;
        },
        .@"join-output" => {
            o.raw_out = true;
            o.end = "";
        },
        .@"ascii-output" => o.style.ascii = true,
        .@"sort-keys" => o.style.sort = true,
        .@"color-output" => o.color = true,
        .@"monochrome-output" => o.color = false,
        .tab => {
            o.style.tab = true;
            o.style.indent = 0;
        },
        .indent => {
            const n = std.fmt.parseInt(i32, a[0], 10) catch core.usageErr(2, "--indent takes a number", .{});
            if (n < 0) core.usageErr(2, "Cannot indent less than zero", .{});
            if (n > 7) core.usageErr(2, "Cannot indent more than 7 characters", .{});
            o.style.tab = false;
            o.style.indent = @intCast(n);
        },
        .unbuffered => o.unbuffered = true,
        .stream => stream = true,
        .@"stream-errors" => {
            stream = true;
            stream_errors = true;
        },
        .seq => seq = true,
        .@"from-file" => o.from_file = true,
        .arg => define(named, a[0], text(a[1])),
        .argjson => define(named, a[0], value(a[1], "--argjson")),
        .rawfile => define(named, a[0], text(content(x, a))),
        .slurpfile, .argfile => {
            var r: json.Reader = .{ .buf = content(x, a) };
            const list = val.Arr.make();
            while (r.next() catch core.die(2, "Bad JSON in --{t} {s} {s}: {s}", .{ x, a[0], a[1], r.message(core.arena) })) |v| list.push(v);
            const one = x == .argfile and list.items.items.len == 1;
            define(named, a[0], if (one) list.items.items[0] else .{ .arr = list });
        },
        .args => o.rest = .strings,
        .jsonargs => o.rest = .values,
        .@"exit-status" => o.exit_status = true,
        .version => core.version(),
        .help => core.help(),
        .@"build-configuration" => {
            out.write("decNumber oniguruma-syntax\n");
            sys.exit(core.finish(0));
        },
    }
}

fn define(named: *val.Obj, name: []const u8, v: Value) void {
    if (named.get(name) == null) named.set(name, v);
}

fn content(x: Option, a: []const []const u8) []const u8 {
    return core.input.readFile(a[1]) catch |e| core.dieErr(2, e, "Bad JSON in --{t} {s} {s}: Could not open {s}", .{ x, a[0], a[1], a[1] });
}

fn text(s: []const u8) Value {
    const x = val.Str.make(s);
    json.repair(&x.b);
    return .{ .str = x };
}

fn value(s: []const u8, comptime what: []const u8) Value {
    var why: []const u8 = "";
    return json.parse(s, &why) catch core.usageErr(2, "Invalid JSON text passed to " ++ what, .{});
}

/// JQ_COLORS holds colors for null, false, true, numbers, strings, arrays, objects
/// and keys, with colons between them.
fn colors() *const json.Colors {
    const c = core.arena.create(json.Colors) catch core.oom();
    c.* = .{};
    const all = core.getenv("JQ_COLORS") orelse return c;
    for (all) |x| if (!std.ascii.isDigit(x) and x != ';' and x != ':') {
        core.errOut().write("Failed to set $JQ_COLORS\n");
        core.errOut().flush();
        return c;
    };
    var it = std.mem.splitScalar(u8, all, ':');
    inline for (comptime std.meta.fieldNames(json.Colors)) |f| {
        const x = it.next() orelse break;
        @field(c, f) = std.fmt.allocPrint(core.arena, "\x1b[{s}m", .{x}) catch core.oom();
    }
    return c;
}

// ── Input ───────────────────────────────────────────────────────────────────

fn lineNumber() usize {
    return if (reader) |*r| r.lineOfFile() else 0;
}

fn where() []const u8 {
    if (lib.input_name == .null and reader == null) return "<unknown>";
    const name = if (lib.input_name == .str) lib.input_name.str.s() else "<stdin>";
    return std.fmt.allocPrint(core.arena, "{s}:{d}", .{ name, lineNumber() }) catch core.oom();
}

/// Say what the last error was.
fn report() void {
    out.flush();
    const v = lib.raised;
    if (v == .str) {
        // Up to a NUL, which the reference takes for the end.
        const s = v.str.s();
        core.warn("error (at {s}): {s}", .{ where(), s[0 .. std.mem.indexOfScalar(u8, s, 0) orelse s.len] });
    } else {
        var t = json.toText(v, .{});
        defer t.deinit(gpa);
        core.warn("error (at {s}) (not a string): {s}", .{ where(), t.items });
    }
}

/// The next file, or null when there are no more.
fn openNext() ?sys.fd_t {
    if (reader) |*r| {
        if (r.read_error) |e| {
            core.fail(e, "error: Input error", .{});
            status = 2;
            r.read_error = null;
        }
        if (r.fd) |fd| if (fd != 0) sys.close(fd);
    }
    if (files.len == 0) {
        if (next_file > 0) return null;
        next_file = 1;
        return 0;
    }
    while (next_file < files.len) {
        const f = files[next_file];
        next_file += 1;
        const fd = if (std.mem.eql(u8, f, "-")) 0 else sys.open(f, .{}) catch |e| {
            core.fail(e, "error: Could not open file {s}", .{f});
            status = 2;
            continue;
        };
        lib.input_name.drop();
        lib.input_name = text(f);
        return fd;
    }
    return null;
}

/// Start reading, unless that has been done or there is nothing to read.
fn begin() ?*json.Reader {
    if (reader == null) {
        reader = .fromFile(openNext() orelse return null);
        reader.?.seq = seq;
        reader.?.streaming = stream;
        reader.?.follow = &openNext;
    }
    return &reader.?;
}

fn nextInput() lib.Fail!?Value {
    if (stopped) return null;
    if (raw) return rawInput();
    if (!slurp) return oneInput();
    if (slurped) return null;
    slurped = true;
    const all = val.Arr.make();
    while (try oneInput()) |v| all.push(v);
    return if (stopped) null else .{ .arr = all };
}

fn oneInput() lib.Fail!?Value {
    const r = begin() orelse return null;
    return r.next() catch {
        const message = r.message(core.arena);
        stopped = true;
        if (stream_errors) {
            const a = val.Arr.make();
            a.push(.text(message));
            a.push(.{ .arr = val.Arr.make() });
            return .{ .arr = a };
        }
        out.flush();
        core.warn("parse error: {s}", .{message});
        status = 5;
        return null;
    };
}

fn rawInput() lib.Fail!?Value {
    if (slurp) {
        if (slurped) return null;
        slurped = true;
    }
    const r = begin() orelse return if (slurp) .text("") else null;
    var line: std.ArrayListUnmanaged(u8) = .empty;
    // A line can go on in the next file.
    while (r.pos < r.buf.len or r.refill()) {
        const rest = r.buf[r.pos..];
        const end = if (slurp) null else std.mem.indexOfScalar(u8, rest, '\n');
        const n = end orelse rest.len;
        line.appendSlice(gpa, rest[0..n]) catch core.oom();
        r.pos += n;
        if (end == null) continue;
        r.pos += 1;
        json.repair(&line);
        return .{ .str = val.Str.own(line) };
    }
    if (line.items.len == 0 and !slurp) {
        line.deinit(gpa);
        return null;
    }
    json.repair(&line);
    return .{ .str = val.Str.own(line) };
}

fn noColor() bool {
    const v = core.getenv("NO_COLOR") orelse return false;
    return v.len > 0;
}
