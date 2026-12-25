//! zdiff - compare files line by line, as GNU diff does.

const std = @import("std");
const core = @import("core");
const diff = @import("zdiff");
const fold = @import("fold.zig");
const sys = core.sys;
const render = diff.render;

pub const std_options = core.std_options;

const help =
    \\Usage: zdiff [OPTION]... FILES
    \\Compare FILES line by line.
    \\
    \\FILES are 'FILE1 FILE2', 'DIR1 DIR2', 'DIR FILE' or 'FILE DIR'. A FILE that is -
    \\means standard input.
    \\
    \\      --normal                  output a normal diff (the default)
    \\  -q, --brief                   report only when files differ
    \\  -s, --report-identical-files  report when two files are the same
    \\  -c, -C NUM, --context[=NUM]   output NUM (default 3) lines of copied context
    \\  -u, -U NUM, --unified[=NUM]   output NUM (default 3) lines of unified context
    \\  -p, --show-c-function         show which C function each change is in
    \\  -F, --show-function-line=RE   show the most recent line matching RE
    \\      --label LABEL             use LABEL instead of file name and time
    \\                                  (can be repeated)
    \\      --color[=WHEN]            color output: never, always, or auto
    \\      --palette=PALETTE         colors, such as 'rs=0:hd=1:ad=32:de=31:ln=36'
    \\
    \\  -t, --expand-tabs             expand tabs to spaces in output
    \\  -T, --initial-tab             make tabs line up by prepending a tab
    \\      --tabsize=NUM             tab stops every NUM (default 8) columns
    \\      --suppress-blank-empty    suppress space or tab before empty output lines
    \\
    \\  -r, --recursive               compare subdirectories too
    \\      --no-dereference          compare symbolic links, not what they point to
    \\  -N, --new-file                treat absent files as empty
    \\  -P, --unidirectional-new-file  treat absent first files as empty
    \\      --ignore-file-name-case   ignore case when comparing file names
    \\      --no-ignore-file-name-case  consider case when comparing file names
    \\  -x, --exclude=PAT             exclude files that match PAT
    \\  -X, --exclude-from=FILE       exclude files that match any pattern in FILE
    \\  -S, --starting-file=FILE      start with FILE when comparing directories
    \\
    \\  -i, --ignore-case             ignore case differences
    \\  -E, --ignore-tab-expansion    ignore changes due to tab expansion
    \\  -Z, --ignore-trailing-space   ignore white space at line end
    \\  -b, --ignore-space-change     ignore changes in the amount of white space
    \\  -w, --ignore-all-space        ignore all white space
    \\  -B, --ignore-blank-lines      ignore changes where lines are all blank
    \\  -I, --ignore-matching-lines=RE  ignore changes where all lines match RE
    \\      --strip-trailing-cr       strip trailing carriage return on input
    \\  -a, --text                    treat all files as text
    \\
    \\  -d, --minimal                 try hard to find a smaller set of changes
    \\      --horizon-lines=NUM       keep NUM lines of the common prefix and suffix
    \\      --speed-large-files       assume large files with many small changes
    \\
    \\      --help                    display this help and exit
    \\  -v, --version                 output version information and exit
    \\
    \\Exit status is 0 if inputs are the same, 1 if different, 2 if trouble.
    \\
;

pub fn main(i: core.Init) u8 {
    core.write_error_status = trouble;
    return core.start(i, "zdiff", help, run);
}

const trouble = 2;

const O = enum { normal, brief, same, context, context_n, unified, unified_n, c_function, section, label, color, palette, expand, initial_tab, tabsize, bare_empty, recursive, no_deref, new_file, new_second, exclude, exclude_from, starting, name_case, no_name_case, case, tabs, trailing, amount, all_space, blank_lines, matching, strip_cr, text, minimal, horizon, speed, digit, old, tty, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .normal, .l = "normal" },
    .{ .id = .brief, .s = 'q', .l = "brief" },
    .{ .id = .same, .s = 's', .l = "report-identical-files" },
    .{ .id = .context, .s = 'c' },
    .{ .id = .context_n, .s = 'C', .arg = .required },
    .{ .id = .context, .l = "context", .arg = .optional },
    .{ .id = .unified, .s = 'u' },
    .{ .id = .unified_n, .s = 'U', .arg = .required },
    .{ .id = .unified, .l = "unified", .arg = .optional },
    .{ .id = .c_function, .s = 'p', .l = "show-c-function" },
    .{ .id = .section, .s = 'F', .l = "show-function-line", .arg = .required },
    .{ .id = .label, .s = 'L', .l = "label", .arg = .required },
    .{ .id = .color, .l = "color", .arg = .optional },
    .{ .id = .palette, .l = "palette", .arg = .required },
    .{ .id = .expand, .s = 't', .l = "expand-tabs" },
    .{ .id = .initial_tab, .s = 'T', .l = "initial-tab" },
    .{ .id = .tabsize, .l = "tabsize", .arg = .required },
    .{ .id = .bare_empty, .l = "suppress-blank-empty" },
    .{ .id = .recursive, .s = 'r', .l = "recursive" },
    .{ .id = .no_deref, .l = "no-dereference" },
    .{ .id = .new_file, .s = 'N', .l = "new-file" },
    .{ .id = .new_second, .s = 'P', .l = "unidirectional-new-file" },
    .{ .id = .exclude, .s = 'x', .l = "exclude", .arg = .required },
    .{ .id = .exclude_from, .s = 'X', .l = "exclude-from", .arg = .required },
    .{ .id = .starting, .s = 'S', .l = "starting-file", .arg = .required },
    .{ .id = .name_case, .l = "ignore-file-name-case" },
    .{ .id = .no_name_case, .l = "no-ignore-file-name-case" },
    .{ .id = .case, .s = 'i', .l = "ignore-case" },
    .{ .id = .tabs, .s = 'E', .l = "ignore-tab-expansion" },
    .{ .id = .trailing, .s = 'Z', .l = "ignore-trailing-space" },
    .{ .id = .amount, .s = 'b', .l = "ignore-space-change" },
    .{ .id = .all_space, .s = 'w', .l = "ignore-all-space" },
    .{ .id = .blank_lines, .s = 'B', .l = "ignore-blank-lines" },
    .{ .id = .matching, .s = 'I', .l = "ignore-matching-lines", .arg = .required },
    .{ .id = .strip_cr, .l = "strip-trailing-cr" },
    .{ .id = .text, .s = 'a', .l = "text" },
    .{ .id = .minimal, .s = 'd', .l = "minimal" },
    .{ .id = .horizon, .l = "horizon-lines", .arg = .required },
    .{ .id = .speed, .s = 'H', .l = "speed-large-files" },
    .{ .id = .digit, .s = '0' },
    .{ .id = .digit, .s = '1' },
    .{ .id = .digit, .s = '2' },
    .{ .id = .digit, .s = '3' },
    .{ .id = .digit, .s = '4' },
    .{ .id = .digit, .s = '5' },
    .{ .id = .digit, .s = '6' },
    .{ .id = .digit, .s = '7' },
    .{ .id = .digit, .s = '8' },
    .{ .id = .digit, .s = '9' },
    // Ignored, as GNU does: for scripts that pass it to hdiff-like programs.
    .{ .id = .old, .s = 'h' },
    // GNU's own tests use this to see colours without a terminal.
    .{ .id = .tty, .l = "-presume-output-tty" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .s = 'v', .l = "version" },
};

// ── Settings ────────────────────────────────────────────────────────────────

var style: ?render.Style = null;
var brief = false;
var tell_same = false;
var as_text = false;
var strip_cr = false;
var recursive = false;
var follow: sys.Follow = .follow;
var new_file = false;
var new_second = false;
var excluded: std.ArrayListUnmanaged([]const u8) = .empty;
var fold_names = false;
var starting: ?[]const u8 = null;
var labels: [2]?[]const u8 = .{ null, null };
/// The options as typed, for the line above each file's changes.
var switches: []const u8 = "";
var compare_options: diff.Options = .{};
var output: render.Options = .{};
var zone: core.time.Zone = undefined;
/// Zone and locale are read when the first header needs them.
var zone_known = false;

/// Memory for one pair of files, reused for the next.
var pair_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

fn tryHelp() noreturn {
    core.out.flush();
    core.errOut().print("{s}: Try '{s} --help' for more information.\n", .{ core.name, core.name });
    core.sys.exit(trouble);
}

fn hint(_: []const []const u8) void {
    tryHelp();
}

fn bad(comptime fmt: []const u8, args: anytype) noreturn {
    core.warn(fmt, args);
    tryHelp();
}

fn setStyle(s: render.Style) void {
    if (style) |now| if (now != s) bad("conflicting output style options", .{});
    style = s;
}

fn count(v: []const u8, comptime what: []const u8) usize {
    if (v.len == 0) bad("invalid " ++ what ++ " {f}", .{core.q(v)});
    var n: usize = 0;
    for (v) |c| {
        if (!std.ascii.isDigit(c)) bad("invalid " ++ what ++ " {f}", .{core.q(v)});
        n = n *| 10 +| (c - '0');
    }
    return @min(n, std.math.maxInt(usize) / 4);
}

fn setContext(n: usize) void {
    output.context = @max(output.context, n);
}

const Patterns = struct {
    list: std.ArrayListUnmanaged([]const u8) = .empty,
    regex: core.regex.Regex = undefined,

    fn add(p: *Patterns, s: []const u8) void {
        // Checked one by one, so that the message names the wrong one.
        _ = compile(&.{s}) catch |e| core.die(trouble, "'{s}': {s}", .{ s, core.regex.message(e) });
        p.list.append(core.arena, s) catch core.oom();
    }

    fn compile(list: []const []const u8) core.regex.CompileError!core.regex.Regex {
        return core.regex.Regex.compileAny(core.arena, list, .{ .utf8 = core.utf8 });
    }

    fn matcher(p: *Patterns) ?diff.Matcher {
        if (p.list.items.len == 0) return null;
        p.regex = compile(p.list.items) catch |e| core.die(trouble, "{s}", .{core.regex.message(e)});
        return .{ .ctx = p, .call = matches };
    }

    fn matches(ctx: *anyopaque, line: []const u8) bool {
        const p: *Patterns = @ptrCast(@alignCast(ctx));
        const r = p.regex.matches(line);
        if (p.regex.gave_up) core.die(trouble, "a pattern with back-references takes too many steps", .{});
        return r;
    }
};
var ignored: Patterns = .{};
var sections: Patterns = .{};

fn width(c: u21) i8 {
    if (c < 0x20 or (c >= 0x7f and c < 0xa0)) return -1;
    return core.text.width.of(c);
}

fn run(args: []const []const u8) u8 {
    var p: P = .init(args, &options);
    p.usage_status = trouble;
    p.hint = hint;
    var colour: enum { never, always, auto } = .never;
    var palette: render.Palette = .{};
    var palette_text: ?[]const u8 = null;
    var tab: usize = 8;
    var expand = false;
    var presume_tty = false;
    var typed_context: ?usize = null;
    var explicit_context = false;
    var in_number = false;
    var space: struct { tabs: bool = false, trailing: bool = false, amount: bool = false, all: bool = false } = .{};
    output.context = 0;
    while (p.next()) |o| {
        if (o.id == .digit) {
            const c = p.args[p.i - 1];
            const digit = c[c.len - p.cluster.len - 1] - '0';
            typed_context = (if (in_number) typed_context.? else 0) *| 10 +| digit;
            in_number = true;
            continue;
        }
        in_number = false;
        switch (o.id) {
            .normal => setStyle(.normal),
            .brief => brief = true,
            .same => tell_same = true,
            .context, .context_n, .unified, .unified_n => {
                setStyle(if (o.id == .context or o.id == .context_n) .context else .unified);
                setContext(if (o.value) |v| count(v, "context length") else 3);
                if (o.value != null) explicit_context = true;
            },
            .c_function => {
                sections.add("^[[:alpha:]$_]");
                if (style == null) output.section = null;
                show_function = true;
            },
            .section => sections.add(o.value.?),
            .label => {
                if (labels[0] == null) labels[0] = o.value.? else if (labels[1] == null) labels[1] = o.value.? else core.die(trouble, "too many file label options", .{});
            },
            .color => {
                const v = o.value orelse "auto";
                colour = std.meta.stringToEnum(@TypeOf(colour), v) orelse bad("invalid color {f}", .{core.q(v)});
            },
            .palette => palette_text = o.value.?,
            .expand => expand = true,
            .initial_tab => output.initial_tab = true,
            .tabsize => {
                tab = count(o.value.?, "tabsize");
                if (tab == 0 or tab > std.math.maxInt(i32)) bad("invalid tabsize {f}", .{core.q(o.value.?)});
            },
            .bare_empty => output.bare_empty = true,
            .recursive => recursive = true,
            .no_deref => follow = .nofollow,
            .new_file => new_file = true,
            .new_second => new_second = true,
            .exclude => excluded.append(core.arena, o.value.?) catch core.oom(),
            .exclude_from => excludeFrom(o.value.?),
            .starting => starting = o.value.?,
            .name_case => fold_names = true,
            .no_name_case => fold_names = false,
            .case => compare_options.ignore_case = true,
            .tabs => space.tabs = true,
            .trailing => space.trailing = true,
            .amount => space.amount = true,
            .all_space => space.all = true,
            .blank_lines => compare_options.ignore_blank = true,
            .matching => ignored.add(o.value.?),
            .strip_cr => strip_cr = true,
            .text => as_text = true,
            .minimal => compare_options.minimal = true,
            .horizon => compare_options.horizon = @max(compare_options.horizon, count(o.value.?, "horizon length")),
            .speed => compare_options.speed_large = true,
            .tty => presume_tty = true,
            .digit, .old => {},
            .help => core.help(),
            .version => core.version(),
        }
    }
    const names = p.operands.items;
    if (names.len < 2) bad("missing operand after {f}", .{core.q(if (args.len > 0) args[args.len - 1] else core.name)});
    if (names.len > 2) bad("extra operand {f}", .{core.q(names[2])});

    if (style == null and show_function) {
        style = .context;
        setContext(3);
    }
    output.style = style orelse .normal;
    if (typed_context) |n| if (output.style != .normal) {
        output.context = if (explicit_context) @max(output.context, n) else n;
    };
    if (output.style == .normal) output.context = 0;
    compare_options.horizon = @max(compare_options.horizon, output.context);
    compare_options.space = if (space.all) .all else if (space.amount) .amount else if (space.tabs and space.trailing) .tabs_and_trailing else if (space.tabs) .tabs else if (space.trailing) .trailing else .exact;
    compare_options.tab = @intCast(tab);
    if (core.utf8) compare_options.chars = .{ .utf8 = true, .lower = fold.lower, .space = fold.space, .width = width };
    var seed: [8]u8 = undefined;
    // Without random bytes the comparison still works; it only loses its defence
    // against lines chosen to collide.
    sys.random(&seed) catch @memset(&seed, 0x5a);
    compare_options.seed = std.mem.readInt(u64, &seed, .little);
    compare_options.ignore_lines = ignored.matcher();
    output.section = sections.matcher();
    output.chars = compare_options.chars;
    if (expand) output.expand = @intCast(tab);
    const dumb = std.mem.eql(u8, core.getenv("TERM") orelse "", "dumb");
    if (colour == .always or (colour == .auto and !dumb and (presume_tty or sys.isatty(1)))) {
        if (palette_text) |t| if (!parsePalette(t, &palette)) {
            core.warn("unparsable value for --palette", .{});
            colour = .never;
        };
        if (colour != .never) output.palette = palette;
    }
    switches = typedOptions(args, names);

    return compareTop(names[0], names[1]);
}

var show_function = false;

/// "xx=..:yy=.." with only digits and semicolons in the values, since they go to the
/// terminal as they are.
fn parsePalette(text: []const u8, p: *render.Palette) bool {
    var ok = true;
    var it = std.mem.splitScalar(u8, text, ':');
    while (it.next()) |item| {
        if (item.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, item, '=') orelse return false;
        const v = item[eq + 1 ..];
        for (v) |c| if (!std.ascii.isDigit(c) and c != ';') return false;
        const names = .{ .{ "rs", "reset" }, .{ "hd", "header" }, .{ "ad", "added" }, .{ "de", "deleted" }, .{ "ln", "line" } };
        inline for (names) |n| {
            if (std.mem.eql(u8, item[0..eq], n[0])) {
                @field(p, n[1]) = v;
                break;
            }
        } else {
            core.warn("unrecognized prefix: {f}", .{core.qf(item[0..eq])});
            ok = false;
        }
    }
    return ok;
}

fn excludeFrom(path: []const u8) void {
    const fd = if (std.mem.eql(u8, path, "-")) 0 else sys.open(path, .{}) catch |e| core.dieErr(trouble, e, "{f}", .{core.qf(path)});
    defer if (fd != 0) sys.close(fd);
    const all = core.input.readAll(fd) catch |e| core.dieErr(trouble, e, "{f}", .{core.qf(path)});
    var it = std.mem.splitScalar(u8, all, '\n');
    while (it.next()) |l| {
        const t = std.mem.trimEnd(u8, l, " \t\r\x0b\x0c");
        if (t.len > 0) excluded.append(core.arena, t) catch core.oom();
    }
}

/// Every argument that is not an operand, each with a space in front.
fn typedOptions(args: []const []const u8, operands: []const []const u8) []const u8 {
    var w: std.Io.Writer.Allocating = .init(core.arena);
    var k: usize = 0;
    for (args) |a| {
        if (k < operands.len and a.ptr == operands[k].ptr) {
            k += 1;
            continue;
        }
        w.writer.print(" {f}", .{core.qf(a)}) catch core.oom();
    }
    return w.written();
}

// ── Files ───────────────────────────────────────────────────────────────────

/// One side of a comparison. `st` is null for a file that is absent and counts as
/// empty.
const File = struct {
    dir: sys.fd_t,
    /// The name inside `dir`; null for standard input.
    name: ?[]const u8,
    shown: []const u8,
    st: ?sys.Stat,

    fn isDir(f: File) bool {
        return f.st != null and f.st.?.isDir();
    }

    fn open(f: File) sys.Error!sys.fd_t {
        const name = f.name orelse return 0;
        return sys.openAt(f.dir, name, .{ .nofollow = follow == .nofollow });
    }

    fn close(f: File, fd: sys.fd_t) void {
        if (f.name != null) sys.close(fd);
    }
};

fn topFile(name: []const u8) sys.Error!File {
    const input = std.mem.eql(u8, name, "-");
    return .{
        .dir = sys.cwd,
        .name = if (input) null else name,
        .shown = name,
        .st = if (input) try sys.fstat(0) else try sys.statAt(sys.cwd, name, follow),
    };
}

fn lastPart(path: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, path, "/");
    return if (std.mem.lastIndexOfScalar(u8, t, '/')) |i| t[i + 1 ..] else t;
}

fn compareTop(a: []const u8, b: []const u8) u8 {
    var f: [2]File = undefined;
    var absent: [2]?anyerror = .{ null, null };
    for (&f, &absent, [2][]const u8{ a, b }) |*x, *err, name| {
        x.* = topFile(name) catch |e| {
            err.* = e;
            x.* = .{ .dir = sys.cwd, .name = name, .shown = name, .st = null };
            continue;
        };
    }
    var status: u8 = 0;
    for (absent, f, 0..) |err, x, i| if (err) |e| {
        const allowed = e == error.ENOENT and absent[1 - i] == null and (new_file or (new_second and i == 0));
        if (allowed) continue;
        core.fail(e, "{f}", .{core.qf(x.shown)});
        status = trouble;
    };
    if (status != 0) return status;

    // FILE DIR means FILE DIR/FILE.
    for (0..2) |i| {
        const o = f[1 - i];
        if (!f[i].isDir() or o.isDir() or o.st == null) continue;
        if (o.name == null) {
            core.warn("cannot compare {f} to a directory", .{core.q("-")});
            return trouble;
        }
        f[i] = inside(f[i], lastPart(o.shown)) orelse return trouble;
        break;
    }
    return comparePair(f[0], f[1], null);
}

/// The file called `name` in a directory given as an operand, which can be standard
/// input. Null if there is none, which has then been reported.
fn inside(d: File, name: []const u8) ?File {
    var leaf = name;
    var from: sys.fd_t = 0;
    if (d.name) |dir| if (sys.openAt(sys.cwd, dir, .{ .directory = true })) |fd| {
        from = fd;
    } else |e| {
        core.fail(e, "{f}", .{core.qf(d.shown)});
        return null;
    };
    if (fold_names) if (sys.statAt(from, name, .nofollow)) |_| {} else |_| {
        const all = entries(core.arena, from, false) catch &.{};
        for (all) |n| if (orderNames(n, name) == .eq) {
            leaf = n;
            break;
        };
    };
    const shown = core.join(d.shown, leaf);
    const st = sys.statAt(from, leaf, follow) catch |e| {
        core.fail(e, "{f}", .{core.qf(shown)});
        return null;
    };
    return .{ .dir = from, .name = leaf, .shown = shown, .st = st };
}

fn comparePair(a: File, b: File, up: ?*const Level) u8 {
    if (a.isDir() or b.isDir()) {
        const both = (a.isDir() or a.st == null) and (b.isDir() or b.st == null);
        if (!both) return kindsDiffer(a, b);
        if (a.st != null and b.st != null and a.st.?.same(b.st.?)) return 0;
        if (up != null and !recursive) {
            core.out.print("Common subdirectories: {f} and {f}\n", .{ core.qf(a.shown), core.qf(b.shown) });
            return 0;
        }
        return compareDirs(a, b, up);
    }
    if (a.st != null and b.st != null) {
        const x = a.st.?;
        const y = b.st.?;
        if (x.isLink() and y.isLink()) return compareLinks(a, b);
        if (up != null or x.isLink() or y.isLink()) {
            if (!(x.isReg() and y.isReg())) {
                if (x.kind() == y.kind() and x.isDevice()) return compareDevices(a, b);
                if (up != null and x.same(y)) return 0;
                return kindsDiffer(a, b);
            }
        }
    } else if (up != null) {
        // GNU gives an absent file the type of the other one. That makes sense for all
        // but links, where it then fails to read the absent one.
        const there = a.st orelse b.st.?;
        if (there.isLink()) {
            only(up.?, if (a.st != null) 0 else 1, (if (a.st != null) a else b).name.?);
            return 1;
        }
        if (!there.isReg()) {
            var none = there;
            none.rdev_major = 0;
            none.rdev_minor = 0;
            var x = a;
            var y = b;
            if (a.st == null) x.st = none else y.st = none;
            return if (there.isDevice()) compareDevices(x, y) else kindsDiffer(x, y);
        }
    }
    return compareContents(a, b, up != null);
}

fn kindName(f: File) []const u8 {
    const s = f.st.?;
    return switch (s.kind()) {
        sys.S.IFREG => if (s.size == 0) "regular empty file" else "regular file",
        sys.S.IFDIR => "directory",
        sys.S.IFLNK => "symbolic link",
        sys.S.IFCHR => "character special file",
        sys.S.IFBLK => "block special file",
        sys.S.IFIFO => "fifo",
        sys.S.IFSOCK => "socket",
        else => "weird file",
    };
}

fn kindsDiffer(a: File, b: File) u8 {
    core.out.print("File {f} is a {s} while file {f} is a {s}\n", .{ core.qf(a.shown), kindName(a), core.qf(b.shown), kindName(b) });
    return 1;
}

fn compareLinks(a: File, b: File) u8 {
    var bufs: [2][4096]u8 = undefined;
    var to: [2][]const u8 = undefined;
    for ([2]File{ a, b }, &bufs, &to) |f, *buf, *t| {
        t.* = sys.readlinkAt(f.dir, f.name.?, buf) catch |e| {
            core.fail(e, "{f}", .{core.qf(f.shown)});
            return trouble;
        };
    }
    if (std.mem.eql(u8, to[0], to[1])) {
        if (tell_same) identical(a, b);
        return 0;
    }
    core.out.print("Symbolic links {f} -> {f} and {f} -> {f} differ\n", .{ core.q(a.shown), core.q(to[0]), core.q(b.shown), core.q(to[1]) });
    return 1;
}

fn compareDevices(a: File, b: File) u8 {
    const x = a.st.?;
    const y = b.st.?;
    if (x.rdev_major == y.rdev_major and x.rdev_minor == y.rdev_minor) {
        if (tell_same) identical(a, b);
        return 0;
    }
    core.out.print("{s} special files {f} ({d}, {d}) and {f} ({d}, {d}) differ\n", .{
        if (x.kind() == sys.S.IFCHR) "Character" else "Block",
        core.q(a.shown),
        x.rdev_major,
        x.rdev_minor,
        core.q(b.shown),
        y.rdev_major,
        y.rdev_minor,
    });
    return 1;
}

/// The labels, which are shown as they are, or the names.
fn messageNames(a: File, b: File) [2]core.Quoted {
    return .{
        if (labels[0]) |s| .{ .s = s, .style = .literal } else core.qf(a.shown),
        if (labels[1]) |s| .{ .s = s, .style = .literal } else core.qf(b.shown),
    };
}

fn identical(a: File, b: File) void {
    const l = messageNames(a, b);
    core.out.print("Files {f} and {f} are identical\n", .{ l[0], l[1] });
}

fn filesDiffer(kind: []const u8, a: File, b: File) u8 {
    const l = messageNames(a, b);
    core.out.print("{s} {f} and {f} differ\n", .{ kind, l[0], l[1] });
    return 1;
}

// ── Directories ─────────────────────────────────────────────────────────────

/// A pair of directories being compared, and the ones they are in.
const Level = struct {
    up: ?*const Level,
    dirs: [2]File,
};

fn only(level: *const Level, side: usize, name: []const u8) void {
    core.out.print("Only in {f}: {f}\n", .{ core.qf(level.dirs[side].shown), core.qf(name) });
}

fn skipped(name: []const u8) bool {
    for (excluded.items) |pat| {
        if (core.glob.match(pat, name, .{ .utf8 = core.utf8 })) return true;
    }
    return false;
}

fn orderNames(a: []const u8, b: []const u8) std.math.Order {
    if (!fold_names) return sys.collate(a, b);
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        const x = diff.decode(a, i, core.utf8);
        const y = diff.decode(b, j, core.utf8);
        // A byte that is no character comes after all that are.
        const p = if (x.bad) @as(u32, x.c) + 0x110000 else fold.lower(x.c);
        const q = if (y.bad) @as(u32, y.c) + 0x110000 else fold.lower(y.c);
        if (p != q) return std.math.order(p, q);
        i += x.len;
        j += y.len;
    }
    return std.math.order(a.len - i, b.len - j);
}

/// Several names can be equal but for case. Of those, let the ones that are really the
/// same be compared with each other.
fn preferSame(names: [][]const u8, at: usize, wanted: []const u8) bool {
    for (names[at..]) |*n| {
        if (orderNames(n.*, wanted) != .eq) return false;
        if (std.mem.eql(u8, n.*, wanted)) {
            std.mem.swap([]const u8, n, &names[at]);
            return true;
        }
    }
    return false;
}

/// The names in a directory in order, without the excluded ones.
fn entries(a: std.mem.Allocator, fd: sys.fd_t, top: bool) sys.Error![][]const u8 {
    var d: sys.Dir = .{ .fd = fd };
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    while (try d.nextChild()) |e| {
        if (skipped(e.name)) continue;
        if (top) if (starting) |s| if (orderNames(e.name, s) == .lt) continue;
        names.append(a, a.dupe(u8, e.name) catch core.oom()) catch core.oom();
    }
    std.mem.sortUnstable([]const u8, names.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            const o = orderNames(x, y);
            return if (o == .eq) std.mem.lessThan(u8, x, y) else o == .lt;
        }
    }.less);
    return names.items;
}

/// Whether a directory is one of those it is in; an absent one counts as such.
fn loops(level: Level, side: usize) bool {
    const st = level.dirs[side].st orelse return true;
    var up = level.up;
    while (up) |x| : (up = x.up) {
        if (x.dirs[side].st) |above| if (above.same(st)) return true;
    }
    return false;
}

fn compareDirs(a: File, b: File, up: ?*const Level) u8 {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const level: Level = .{ .up = up, .dirs = .{ a, b } };

    // Links that lead back up on both sides would be followed for ever. If only one
    // does, the other side ends the descent.
    if (loops(level, 0) and loops(level, 1)) {
        core.warn("{f}: recursive directory loop", .{core.qf((if (a.st != null) a else b).shown)});
        return trouble;
    }

    var fds: [2]?sys.fd_t = .{ null, null };
    defer for (fds) |fd| if (fd) |x| sys.close(x);
    var names: [2][][]const u8 = .{ &.{}, &.{} };
    var status: u8 = 0;
    for (level.dirs, &fds, &names) |f, *fd, *n| {
        if (f.st == null) continue;
        fd.* = sys.openAt(f.dir, f.name.?, .{ .directory = true, .nofollow = follow == .nofollow and up != null }) catch |e| {
            core.fail(e, "{f}", .{core.qf(f.shown)});
            status = trouble;
            continue;
        };
        n.* = entries(arena, fd.*.?, up == null) catch |e| {
            core.fail(e, "{f}", .{core.qf(f.shown)});
            status = trouble;
            continue;
        };
    }
    if (status != 0) return status;

    var i: usize = 0;
    var j: usize = 0;
    while ((i < names[0].len or j < names[1].len) and !core.out.failed()) {
        const order: std.math.Order = if (i == names[0].len) .gt else if (j == names[1].len) .lt else orderNames(names[0][i], names[1][j]);
        if (order == .eq and !std.mem.eql(u8, names[0][i], names[1][j]) and !preferSame(names[1], j, names[0][i]))
            _ = preferSame(names[0], i, names[1][j]);
        const here = [2]bool{ order != .gt, order != .lt };
        const name = if (here[0]) names[0][i] else names[1][j];
        if (here[0]) i += 1;
        if (here[1]) j += 1;
        const other = if (order == .eq) names[1][j - 1] else name;
        status = @max(status, compareEntry(&level, fds, here, .{ name, other }));
    }
    return status;
}

fn compareEntry(level: *const Level, fds: [2]?sys.fd_t, here: [2]bool, name: [2][]const u8) u8 {
    if (!(here[0] and here[1]) and !new_file and !(new_second and here[1])) {
        only(level, if (here[0]) 0 else 1, name[0]);
        return 1;
    }
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    var f: [2]File = undefined;
    for (&f, level.dirs, fds, here, name) |*x, dir, fd, is_here, n| {
        const sep: []const u8 = if (std.mem.endsWith(u8, dir.shown, "/")) "" else "/";
        x.* = .{
            .dir = fd orelse sys.cwd,
            .name = n,
            .shown = std.mem.concat(arena_state.allocator(), u8, &.{ dir.shown, sep, n }) catch core.oom(),
            .st = null,
        };
        if (is_here) x.st = sys.statAt(x.dir, n, follow) catch |e| {
            core.fail(e, "{f}", .{core.qf(x.shown)});
            return trouble;
        };
    }
    return comparePair(f[0], f[1], level);
}

// ── Contents ────────────────────────────────────────────────────────────────

/// A file read bit by bit: `head` first, then the rest.
const Source = struct {
    fd: ?sys.fd_t,
    head: []const u8,

    fn read(s: *Source, buf: []u8) sys.Error!usize {
        const n = @min(s.head.len, buf.len);
        @memcpy(buf[0..n], s.head[0..n]);
        s.head = s.head[n..];
        if (n == buf.len) return n;
        return n + try sys.readFull(s.fd orelse return n, buf[n..]);
    }

    /// Everything that is left.
    fn all(s: *Source, a: std.mem.Allocator, expected: u64) sys.Error![]u8 {
        // Never less than the first piece, and one byte more than expected, so that
        // the end is seen without growing.
        var room: usize = s.head.len + 4096;
        if (expected < 1 << 40) room = @max(room, @as(usize, @intCast(expected)) + 1);
        var buf = a.alloc(u8, room) catch core.oom();
        var n: usize = 0;
        while (true) {
            const got = try s.read(buf[n..]);
            n += got;
            if (n < buf.len) return buf[0..n];
            const more = a.alloc(u8, buf.len * 2) catch core.oom();
            @memcpy(more[0..n], buf);
            a.free(buf);
            buf = more;
        }
    }
};

fn compareContents(a: File, b: File, nested: bool) u8 {
    if (a.st != null and b.st != null and a.st.?.same(b.st.?) and ((a.name == null) == (b.name == null))) {
        if (tell_same) identical(a, b);
        return 0;
    }
    const files = [2]File{ a, b };
    const o = compare_options;
    const plain = !o.ignore_case and o.space == .exact and !o.ignore_blank and o.ignore_lines == null and !strip_cr;
    // Sizes settle it without reading; some special files claim to have none.
    if (brief and plain and a.st != null and b.st != null and a.st.?.isReg() and b.st.?.isReg() and
        a.name != null and b.name != null and a.st.?.size != b.st.?.size and a.st.?.size > 0 and b.st.?.size > 0)
        return filesDiffer("Files", a, b);

    _ = pair_state.reset(.{ .retain_with_limit = 64 << 20 });
    const arena = pair_state.allocator();

    var fds: [2]?sys.fd_t = .{ null, null };
    defer for (files, fds) |f, fd| if (fd) |x| f.close(x);
    var failed = false;
    for (files, &fds) |f, *fd| if (f.st != null) {
        fd.* = f.open() catch |e| {
            core.fail(e, "{f}", .{core.qf(f.shown)});
            failed = true;
            continue;
        };
    };
    if (failed) return trouble;

    // A NUL in the first block of either file makes the pair binary.
    var block: usize = 4096;
    for (files) |f| if (f.st) |s| {
        block = @max(block, @min(s.blksize, 1 << 20));
    };
    var sources: [2]Source = undefined;
    var binary = false;
    for (files, fds, &sources) |f, fd, *s| {
        s.* = .{ .fd = fd, .head = "" };
        const x = fd orelse continue;
        const head = arena.alloc(u8, block) catch core.oom();
        s.head = head[0 .. sys.readFull(x, head) catch |e| return readFailed(f, e)];
        if (!as_text and std.mem.indexOfScalar(u8, s.head, 0) != null) binary = true;
    }

    if (binary or (brief and plain)) {
        const size = 1 << 17;
        const bufs = [2][]u8{ arena.alloc(u8, size) catch core.oom(), arena.alloc(u8, size) catch core.oom() };
        while (true) {
            var got: [2]usize = undefined;
            for (files, &sources, bufs, &got) |f, *s, buf, *n| n.* = s.read(buf) catch |e| return readFailed(f, e);
            if (got[0] != got[1] or !std.mem.eql(u8, bufs[0][0..got[0]], bufs[1][0..got[1]]))
                return filesDiffer(if (brief) "Files" else "Binary files", a, b);
            if (got[0] < size) break;
        }
        if (tell_same) identical(a, b);
        return 0;
    }

    var bytes: [2][]u8 = undefined;
    for (files, &sources, &bytes) |f, *s, *t| {
        const size = if (f.st) |st| (if (st.isReg()) st.size else 0) else 0;
        t.* = s.all(arena, size) catch |e| return readFailed(f, e);
        if (strip_cr) t.* = stripReturns(t.*);
    }
    if (std.mem.eql(u8, bytes[0], bytes[1])) {
        if (tell_same) identical(a, b);
        return 0;
    }
    return compareText(arena, a, b, .{ bytes[0], bytes[1] }, nested) catch |e| switch (e) {
        error.OutOfMemory => core.oom(),
        error.TooManyLines => {
            core.warn("{f}: too many lines", .{core.qf(a.shown)});
            return trouble;
        },
        error.WriteFailed => trouble,
    };
}

fn readFailed(f: File, e: anyerror) u8 {
    core.fail(e, "{f}", .{core.qf(f.shown)});
    return trouble;
}

/// Remove each carriage return in front of a newline.
fn stripReturns(s: []u8) []u8 {
    var n: usize = 0;
    for (s, 0..) |c, i| {
        if (c == '\r' and i + 1 < s.len and s[i + 1] == '\n') continue;
        s[n] = c;
        n += 1;
    }
    return s[0..n];
}

fn compareText(arena: std.mem.Allocator, a: File, b: File, bytes: [2][]const u8, nested: bool) !u8 {
    const x: diff.Text = try .init(arena, bytes[0]);
    const y: diff.Text = try .init(arena, bytes[1]);
    const changes = try diff.compare(arena, x, y, compare_options);
    const differ = for (changes) |c| {
        if (!c.ignore) break true;
    } else false;
    if (!differ) {
        if (tell_same) identical(a, b);
        return 0;
    }
    if (brief) return filesDiffer("Files", a, b);
    if (nested) core.out.print("{s}{s} {s} {s}\n", .{ core.name, switches, try quoted(arena, a.shown), try quoted(arena, b.shown) });
    const header: render.Header = if (output.style == .normal) .{ .a = "", .b = "" } else .{
        .a = labels[0] orelse try heading(arena, a),
        .b = labels[1] orelse try heading(arena, b),
    };
    _ = try render.write(&core.out.w, x, y, changes, header, output);
    return 1;
}

/// A name as `patch` reads it back: in double quotes with C escapes if it has a
/// blank, a quote, a backslash or a character that cannot be shown.
fn quoted(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    var i: usize = 0;
    while (i < name.len) {
        const n = shownLength(name, i);
        if (n == 0 or name[i] == ' ' or name[i] == '"' or name[i] == '\\') break;
        i += n;
    } else return name;
    var w: std.Io.Writer.Allocating = .init(a);
    const o = &w.writer;
    try o.writeByte('"');
    i = 0;
    while (i < name.len) {
        const n = shownLength(name, i);
        const c = name[i];
        if (n > 0) {
            if (c == '"' or c == '\\') try o.writeByte('\\');
            try o.writeAll(name[i..][0..n]);
        } else switch (c) {
            7...13 => try o.writeAll(&.{ '\\', "abtnvfr"[c - 7] }),
            else => try o.print("\\{o:0>3}", .{c}),
        }
        i += @max(n, 1);
    }
    try o.writeByte('"');
    return w.written();
}

/// Bytes of the character at `i` if a terminal can show it, else 0.
fn shownLength(s: []const u8, i: usize) usize {
    const c = diff.decode(s, i, core.utf8);
    return if (c.bad or width(c.c) < 0) 0 else c.len;
}

/// Name, tab and time of last change.
fn heading(a: std.mem.Allocator, f: File) ![]const u8 {
    if (!zone_known) {
        zone = .local();
        zone_known = true;
    }
    const t: sys.Time = if (f.st) |s| (if (f.name == null and !s.isReg()) sys.now(.real) else s.mtime) else .{};
    var k: core.quote.Buf = .{};
    const plain = output.style == .context and !timeLocale();
    core.time.strftime(&k, if (plain) "%a %b %e %T %Y" else "%Y-%m-%d %H:%M:%S.%N %z", zone.tm(t));
    return std.fmt.allocPrint(a, "{s}\t{s}", .{ try quoted(a, f.shown), k.text() });
}

/// Whether dates are to be written for a locale other than C.
fn timeLocale() bool {
    for ([_][]const u8{ "LC_ALL", "LC_TIME", "LANG" }) |k| {
        const v = core.getenv(k) orelse continue;
        if (v.len > 0) return !std.mem.eql(u8, v, "C") and !std.mem.eql(u8, v, "POSIX");
    }
    return false;
}
