//! The command line, and MAKEFLAGS, which carries it to other makes.
const std = @import("std");
const text = @import("text.zig");
const make = @import("make.zig");
const vars = @import("vars.zig");
const expand = @import("expand.zig");
const sysm = @import("sys.zig");
const files = @import("files.zig");
const Make = make.Make;
const Error = make.Error;
const List = text.List;
const eql = text.eql;

pub const Debug = struct {
    basic: bool = false,
    verbose: bool = false,
    implicit: bool = false,
    jobs: bool = false,
    makefile: bool = false,
    print: bool = false,
    why: bool = false,
};
pub const Sync = enum { none, line, target, recurse };
pub const Shuffle = union(enum) { none, reverse, identity, seed: u64 };

/// Later ones win over the same or an earlier source.
const Source = enum(u8) { unset, makefile, env, command };

fn Choice(comptime T: type) type {
    return struct {
        value: T,
        source: Source = .unset,

        fn set(c: *@This(), v: T, s: Source) void {
            if (@intFromEnum(s) < @intFromEnum(c.source)) return;
            c.* = .{ .value = v, .source = s };
        }
    };
}

const Strings = std.ArrayList([]const u8);

pub const Options = struct {
    always_make: bool = false,
    debug: Debug = .{},
    debug_all: bool = false,
    debug_words: Strings = .empty,
    env_overrides: bool = false,
    ignore_errors: bool = false,
    include_dirs: Strings = .empty,
    /// null: not given. 0: without limit.
    jobs: Choice(?usize) = .{ .value = null },
    keep_going: Choice(bool) = .{ .value = false },
    load: ?f64 = null,
    check_symlinks: bool = false,
    just_print: bool = false,
    sync: Sync = .none,
    sync_word: ?[]const u8 = null,
    print_db: bool = false,
    question: bool = false,
    no_rules: bool = false,
    no_vars: bool = false,
    silent: Choice(bool) = .{ .value = false },
    touch: bool = false,
    trace: bool = false,
    version: bool = false,
    help: bool = false,
    print_dir: Choice(?bool) = .{ .value = null },
    warn_undefined: bool = false,
    shuffle: Shuffle = .none,
    shuffle_word: ?[]const u8 = null,
    jobserver_auth: ?[]const u8 = null,
    jobserver_style: ?[]const u8 = null,
    sync_mutex: ?[]const u8 = null,
    evals: Strings = .empty,

    // Of the command line alone.
    chdirs: Strings = .empty,
    makefiles: Strings = .empty,
    old_files: Strings = .empty,
    new_files: Strings = .empty,
    goals: Strings = .empty,
    temp_stdin: ?[]const u8 = null,

    pub fn announceDirectory(o: *const Options, m: *const Make) bool {
        if (!m.ready) return false;
        return o.print_dir.value orelse ((m.level > 0 or o.chdirs.items.len > 0) and !o.silent.value and !o.question);
    }
};

const Kind = enum { flag, required, optional };
const Id = enum {
    ignored,
    always_make,
    directory,
    debug_all,
    debug,
    env_overrides,
    eval,
    file,
    help,
    ignore_errors,
    include_dir,
    jobs,
    jobserver_auth,
    jobserver_style,
    keep_going,
    no_keep_going,
    load,
    check_symlinks,
    just_print,
    old_file,
    sync,
    sync_mutex,
    print_db,
    question,
    no_rules,
    no_vars,
    silent,
    no_silent,
    touch,
    trace,
    version,
    print_dir,
    no_print_dir,
    new_file,
    warn_undefined,
    shuffle,
    temp_stdin,
};
const Long = struct { []const u8, Id, Kind };
const Short = struct { u8, Id, Kind };

const longs = [_]Long{
    .{ "always-make", .always_make, .flag },
    .{ "directory", .directory, .required },
    .{ "debug", .debug, .optional },
    .{ "environment-overrides", .env_overrides, .flag },
    .{ "eval", .eval, .required },
    .{ "file", .file, .required },
    .{ "makefile", .file, .required },
    .{ "help", .help, .flag },
    .{ "ignore-errors", .ignore_errors, .flag },
    .{ "include-dir", .include_dir, .required },
    .{ "jobs", .jobs, .optional },
    .{ "jobserver-auth", .jobserver_auth, .required },
    .{ "jobserver-fds", .jobserver_auth, .required },
    .{ "jobserver-style", .jobserver_style, .required },
    .{ "keep-going", .keep_going, .flag },
    .{ "load-average", .load, .optional },
    .{ "max-load", .load, .optional },
    .{ "check-symlink-times", .check_symlinks, .flag },
    .{ "just-print", .just_print, .flag },
    .{ "dry-run", .just_print, .flag },
    .{ "recon", .just_print, .flag },
    .{ "old-file", .old_file, .required },
    .{ "assume-old", .old_file, .required },
    .{ "output-sync", .sync, .optional },
    .{ "sync-mutex", .sync_mutex, .required },
    .{ "print-data-base", .print_db, .flag },
    .{ "question", .question, .flag },
    .{ "no-builtin-rules", .no_rules, .flag },
    .{ "no-builtin-variables", .no_vars, .flag },
    .{ "silent", .silent, .flag },
    .{ "quiet", .silent, .flag },
    .{ "no-silent", .no_silent, .flag },
    .{ "no-keep-going", .no_keep_going, .flag },
    .{ "stop", .no_keep_going, .flag },
    .{ "touch", .touch, .flag },
    .{ "trace", .trace, .flag },
    .{ "version", .version, .flag },
    .{ "print-directory", .print_dir, .flag },
    .{ "no-print-directory", .no_print_dir, .flag },
    .{ "what-if", .new_file, .required },
    .{ "new-file", .new_file, .required },
    .{ "assume-new", .new_file, .required },
    .{ "warn-undefined-variables", .warn_undefined, .flag },
    .{ "shuffle", .shuffle, .optional },
    .{ "temp-stdin", .temp_stdin, .required },
};
const shorts = [_]Short{
    .{ 'b', .ignored, .flag },       .{ 'm', .ignored, .flag },         .{ 'B', .always_make, .flag },
    .{ 'C', .directory, .required }, .{ 'd', .debug_all, .flag },       .{ 'e', .env_overrides, .flag },
    .{ 'E', .eval, .required },      .{ 'f', .file, .required },        .{ 'h', .help, .flag },
    .{ 'i', .ignore_errors, .flag }, .{ 'I', .include_dir, .required }, .{ 'j', .jobs, .optional },
    .{ 'k', .keep_going, .flag },    .{ 'l', .load, .optional },        .{ 'L', .check_symlinks, .flag },
    .{ 'n', .just_print, .flag },    .{ 'o', .old_file, .required },    .{ 'O', .sync, .optional },
    .{ 'p', .print_db, .flag },      .{ 'q', .question, .flag },        .{ 'r', .no_rules, .flag },
    .{ 'R', .no_vars, .flag },       .{ 's', .silent, .flag },          .{ 'S', .no_keep_going, .flag },
    .{ 't', .touch, .flag },         .{ 'v', .version, .flag },         .{ 'w', .print_dir, .flag },
    .{ 'W', .new_file, .required },
};

pub const help_text =
    \\Usage: make [options] [target] ...
    \\Options:
    \\  -b, -m                      Accepted and ignored.
    \\  -B, --always-make           Remake every target.
    \\  -C DIR, --directory=DIR     Change to DIR first.
    \\  -d                          Print all debugging information.
    \\  --debug[=FLAGS]             Print some: a b v i j m p w n.
    \\  -e, --environment-overrides Variables of the environment win.
    \\  -E TEXT, --eval=TEXT        Read TEXT as part of a makefile.
    \\  -f FILE, --file=FILE, --makefile=FILE
    \\                              Read FILE as a makefile.
    \\  -h, --help                  Print this text.
    \\  -i, --ignore-errors         Ignore errors of recipes.
    \\  -I DIR, --include-dir=DIR   Look for included makefiles in DIR.
    \\  -j [N], --jobs[=N]          Run N jobs at once, or any number.
    \\  --jobserver-style=STYLE     Share job slots by fifo or pipe.
    \\  -k, --keep-going            Go on with other targets after an error.
    \\  -l [N], --load-average[=N], --max-load[=N]
    \\                              Start no more jobs above load N.
    \\  -L, --check-symlink-times   Use the newest time of a link and its target.
    \\  -n, --just-print, --dry-run, --recon
    \\                              Print recipes, do not run them.
    \\  -o FILE, --old-file=FILE, --assume-old=FILE
    \\                              FILE is very old and is not remade.
    \\  -O[TYPE], --output-sync[=TYPE]
    \\                              Group output by target, line, recurse or none.
    \\  -p, --print-data-base       Print the rules and variables.
    \\  -q, --question              Run nothing; the status says if it is up to date.
    \\  -r, --no-builtin-rules      Do without the built-in rules.
    \\  -R, --no-builtin-variables  Do without the built-in variables too.
    \\  --shuffle[=SEED|random|reverse|none]
    \\                              Change the order of goals and prerequisites.
    \\  -s, --silent, --quiet       Do not print recipes.
    \\  --no-silent                 Undo -s.
    \\  -S, --no-keep-going, --stop Undo -k.
    \\  -t, --touch                 Touch targets, do not remake them.
    \\  --trace                     Print why and where each recipe runs.
    \\  -v, --version               Print the version.
    \\  -w, --print-directory       Print the working directory.
    \\  --no-print-directory        Undo -w, also when it is implied.
    \\  -W FILE, --what-if=FILE, --new-file=FILE, --assume-new=FILE
    \\                              FILE is always new.
    \\  --warn-undefined-variables  Warn of references to undefined variables.
    \\
    \\
;

fn built(m: *Make, err: bool) void {
    var buf: [200]u8 = undefined;
    m.put(err, std.fmt.bufPrint(&buf, "This program built for {s}\n", .{m.sys.host}) catch return);
}
pub fn printHelp(m: *Make, err: bool) void {
    m.put(err, help_text);
    built(m, err);
}
pub fn printVersion(m: *Make) void {
    m.put(false, "GNU Make " ++ make.version ++ " compatible: zmake\n");
    built(m, false);
    m.put(false, "zmake is a make in Zig from zig-forge; it is not GNU Make.\n");
}

fn usage(m: *Make, comptime fmt: []const u8, args: anytype, own_name: bool) Error {
    var out: List = .empty;
    defer out.deinit(m.gpa);
    if (own_name) {
        m.warn(.{}, fmt, args);
    } else {
        try out.print(m.gpa, "{s}: " ++ fmt ++ "\n", .{m.argv0} ++ args);
        m.put(true, out.items);
    }
    printHelp(m, true);
    m.exit_code = 2;
    return error.Exit;
}

/// Reads options, assignments and goals. Text of MAKEFLAGS never ends make: what it does
/// not know there, it passes over.
pub fn decode(m: *Make, args: []const []const u8, source: Source) Error!void {
    var i: usize = 0;
    var only_rest = false;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (only_rest or a.len < 2 or a[0] != '-') {
            if (a.len == 0) {
                if (source == .command) return m.fatal(.{}, "empty string invalid as file name", .{});
                continue;
            }
            try word(m, a, source);
            continue;
        }
        if (a[1] == '-') {
            if (a.len == 2) {
                only_rest = true;
                continue;
            }
            const eq = std.mem.indexOfScalar(u8, a, '=');
            const name = a[2 .. eq orelse a.len];
            const l = try findLong(m, name, a, source) orelse continue;
            var arg: ?[]const u8 = if (eq) |e| a[e + 1 ..] else null;
            if (l[2] == .flag and arg != null) {
                if (source != .command) continue;
                return usage(m, "option '--{s}' doesn't allow an argument", .{l[0]}, false);
            }
            if (l[2] == .required and arg == null) {
                i += 1;
                if (i == args.len) {
                    if (source != .command) return;
                    return usage(m, "option '--{s}' requires an argument", .{l[0]}, false);
                }
                arg = args[i];
            }
            try apply(m, l[1], arg, source);
            continue;
        }
        var k: usize = 1;
        while (k < a.len) : (k += 1) {
            const s: Short = for (shorts) |s| {
                if (s[0] == a[k]) break s;
            } else {
                if (source != .command) continue;
                return usage(m, "invalid option -- '{c}'", .{a[k]}, false);
            };
            if (s[2] == .flag) {
                try apply(m, s[1], null, source);
                continue;
            }
            var arg: ?[]const u8 = if (k + 1 < a.len) a[k + 1 ..] else null;
            if (arg == null) {
                const next = if (i + 1 < args.len) args[i + 1] else null;
                if (s[2] == .required) {
                    if (next == null) {
                        if (source != .command) return;
                        return usage(m, "option requires an argument -- '{c}'", .{a[k]}, false);
                    }
                    arg = next;
                    i += 1;
                } else if ((s[0] == 'j' or s[0] == 'l') and next != null and isNumber(next.?, s[0] == 'l')) {
                    arg = next;
                    i += 1;
                }
            }
            try apply(m, s[1], arg, source);
            break;
        }
    }
}
fn isNumber(s: []const u8, dot: bool) bool {
    if (s.len == 0) return false;
    for (s) |b| if (!std.ascii.isDigit(b) and !(dot and b == '.')) return false;
    return true;
}

fn findLong(m: *Make, name: []const u8, whole: []const u8, source: Source) Error!?Long {
    var hit: ?Long = null;
    var many = false;
    for (longs) |l| {
        if (eql(l[0], name)) return l;
        if (!std.mem.startsWith(u8, l[0], name)) continue;
        if (hit) |h| {
            if (h[1] != l[1]) many = true;
        } else hit = l;
    }
    if (hit != null and !many) return hit;
    if (source != .command) return null;
    if (hit == null) return usage(m, "unrecognized option '--{s}'", .{name}, false);
    return usage(m, "option '{s}' is ambiguous", .{whole}, false);
}

fn addUnique(m: *Make, list: *Strings, s: []const u8) Error!void {
    for (list.items) |x| if (eql(x, s)) return;
    try list.append(m.gpa, try m.arena().dupe(u8, s));
}

fn apply(m: *Make, id: Id, arg: ?[]const u8, source: Source) Error!void {
    const o = &m.opt;
    const own = if (arg) |x| try m.arena().dupe(u8, x) else "";
    const cmd = source == .command;
    switch (id) {
        .ignored => {},
        .always_make => o.always_make = true,
        .directory => if (cmd) try o.chdirs.append(m.gpa, own),
        .debug_all => {
            o.debug_all = true;
            o.debug = .{ .basic = true, .verbose = true, .implicit = true, .jobs = true, .makefile = true, .print = o.debug.print, .why = o.debug.why };
        },
        .debug => try setDebug(m, if (arg == null) "basic" else own),
        .env_overrides => o.env_overrides = true,
        .eval => if (source == .makefile) try addUnique(m, &o.evals, own) else try o.evals.append(m.gpa, own),
        .file => if (cmd) try o.makefiles.append(m.gpa, own),
        .help => if (cmd) {
            o.help = true;
        },
        .ignore_errors => o.ignore_errors = true,
        .include_dir => if (eql(own, "-")) {
            o.include_dirs.clearRetainingCapacity();
            try o.include_dirs.append(m.gpa, own);
        } else try addUnique(m, &o.include_dirs, own),
        .jobs => {
            if (arg == null) return o.jobs.set(0, source);
            const n = std.fmt.parseInt(u31, own, 10) catch 0;
            if (n == 0 or !isNumber(own, false)) {
                if (!cmd) return;
                return usage(m, "the '-j' option requires a positive integer argument", .{}, true);
            }
            o.jobs.set(n, source);
        },
        .jobserver_auth => o.jobserver_auth = own,
        .jobserver_style => o.jobserver_style = own,
        .keep_going => o.keep_going.set(true, source),
        .no_keep_going => o.keep_going.set(false, source),
        .load => o.load = if (arg == null) null else @max(std.fmt.parseFloat(f64, own) catch 0, 0),
        .check_symlinks => o.check_symlinks = true,
        .just_print => o.just_print = true,
        .old_file => if (cmd) try o.old_files.append(m.gpa, own),
        .new_file => if (cmd) try o.new_files.append(m.gpa, own),
        .sync => {
            const w = if (arg == null) "target" else own;
            o.sync = std.meta.stringToEnum(Sync, w) orelse return m.fatal(.{}, "unknown output-sync type '{s}'", .{w});
            o.sync_word = w;
        },
        .sync_mutex => o.sync_mutex = own,
        .print_db => o.print_db = true,
        .question => o.question = true,
        .no_rules => o.no_rules = true,
        .no_vars => {
            o.no_vars = true;
            // From a makefile, it takes the rules away when all makefiles are read.
            if (source != .makefile) o.no_rules = true;
        },
        .silent => o.silent.set(true, source),
        .no_silent => o.silent.set(false, source),
        .touch => o.touch = true,
        .trace => o.trace = true,
        .version => if (cmd) {
            o.version = true;
        },
        .print_dir => o.print_dir.set(true, source),
        .no_print_dir => o.print_dir.set(false, source),
        .warn_undefined => o.warn_undefined = true,
        .shuffle => {
            const w = if (arg == null) "random" else own;
            if (eql(w, "none")) {
                o.shuffle = .none;
                o.shuffle_word = null;
            } else if (eql(w, "reverse")) {
                o.shuffle = .reverse;
                o.shuffle_word = w;
            } else if (eql(w, "identity")) {
                o.shuffle = .identity;
                o.shuffle_word = w;
            } else {
                const seed = if (eql(w, "random")) m.sys.random() & 0x7FFF_FFFF else std.fmt.parseInt(u32, w, 10) catch
                    return m.fatal(.{}, "invalid shuffle mode: Invalid value: '{s}'", .{w});
                o.shuffle = .{ .seed = seed };
                o.shuffle_word = try std.fmt.allocPrint(m.arena(), "{d}", .{seed});
            }
        },
        .temp_stdin => o.temp_stdin = own,
    }
}

fn setDebug(m: *Make, s: []const u8) Error!void {
    const o = &m.opt;
    try addUnique(m, &o.debug_words, s);
    var it = std.mem.tokenizeAny(u8, s, ", ");
    while (it.next()) |w| switch (std.ascii.toLower(w[0])) {
        'a' => o.debug = .{ .basic = true, .verbose = true, .implicit = true, .jobs = true, .makefile = true, .print = true, .why = true },
        'b' => o.debug.basic = true,
        'v' => {
            o.debug.basic = true;
            o.debug.verbose = true;
        },
        'i' => {
            o.debug.basic = true;
            o.debug.implicit = true;
        },
        'j' => o.debug.jobs = true,
        'm' => {
            o.debug.basic = true;
            o.debug.makefile = true;
        },
        'n' => o.debug = .{},
        'p' => o.debug.print = true,
        'w' => o.debug.why = true,
        else => return m.fatal(.{}, "unknown debug level specification '{s}'", .{s}),
    };
}

/// An assignment or a goal.
fn word(m: *Make, s: []const u8, source: Source) Error!void {
    if (vars.parseAssignment(s)) |as| {
        const name = try expand.alloc(m, as.name);
        defer m.gpa.free(name);
        if (name.len == 0) return m.fatal(.{}, "empty variable name", .{});
        const v = try vars.assign(m, &m.global.set, name, as.value, as.op, .command, .global, .{});
        // The latest definition stands first in MAKEOVERRIDES.
        for (m.overrides.items) |x| if (eql(x, name)) return;
        _ = v;
        try m.overrides.append(m.gpa, try m.arena().dupe(u8, name));
        return;
    }
    if (source != .command) return;
    const own = try m.arena().dupe(u8, s);
    try m.opt.goals.append(m.gpa, own);
}

/// The words of MAKEFLAGS, whose blanks and backslashes are quoted by backslashes.
fn splitFlags(m: *Make, a: std.mem.Allocator, s: []const u8, dollars: bool) Error![]const []const u8 {
    var list: Strings = .empty;
    var w: List = .empty;
    var in = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const b = s[i];
        if (text.isBlank(b)) {
            if (in) try list.append(a, try w.toOwnedSlice(a));
            in = false;
            continue;
        }
        in = true;
        if ((b == '\\' or (dollars and b == '$' and i + 1 < s.len and s[i + 1] == '$')) and i + 1 < s.len) i += 1;
        try w.append(a, s[i]);
    }
    if (in) try list.append(a, try w.toOwnedSlice(a));
    if (list.items.len > 0 and list.items[0][0] != '-' and std.mem.indexOfScalar(u8, list.items[0], '=') == null)
        list.items[0] = try std.mem.concat(a, u8, &.{ "-", list.items[0] });
    _ = m;
    return list.items;
}

pub fn decodeText(m: *Make, s: []const u8, source: Source) Error!void {
    var tmp: std.heap.ArenaAllocator = .init(m.gpa);
    defer tmp.deinit();
    try decode(m, try splitFlags(m, tmp.allocator(), s, source != .command), source);
}

/// A makefile assigned to MAKEFLAGS: the options count at once.
pub fn makeflagsChanged(m: *Make) Error!void {
    if (m.flags_busy) return;
    const s = try vars.valueOf(m, "MAKEFLAGS");
    defer m.gpa.free(s);
    try fromMakefile(m, s);
}
pub fn makeflagsAdded(m: *Make, more: []const u8) Error!void {
    const s = try expand.alloc(m, more);
    defer m.gpa.free(s);
    try fromMakefile(m, s);
}
fn fromMakefile(m: *Make, s: []const u8) Error!void {
    m.flags_busy = true;
    defer m.flags_busy = false;
    const had_vars = !m.opt.no_vars;
    const dirs = m.opt.include_dirs.items.len;
    try decodeText(m, s, .makefile);
    if (had_vars and m.opt.no_vars) try @import("builtin.zig").removeVariables(m);
    if (m.opt.include_dirs.items.len != dirs) try @import("run.zig").setIncludes(m);
    try define(m, m.jobs_ready);
}

const letters = [_]struct { u8, []const u8 }{
    .{ 'B', "always_make" }, .{ 'd', "debug_all" },      .{ 'e', "env_overrides" }, .{ 'i', "ignore_errors" },
    .{ 'k', "keep_going" },  .{ 'L', "check_symlinks" }, .{ 'n', "just_print" },    .{ 'p', "print_db" },
    .{ 'q', "question" },    .{ 'r', "no_rules" },       .{ 'R', "no_vars" },       .{ 's', "silent" },
    .{ 'S', "" },            .{ 't', "touch" },          .{ 'w', "print_dir" },
};

/// Writes MAKEFLAGS and MFLAGS from the options in force. `all`: with the shared job slots.
pub fn define(m: *Make, all: bool) Error!void {
    const g = m.gpa;
    const o = &m.opt;
    var out: List = .empty;
    defer out.deinit(g);
    inline for (letters) |l| {
        const on = if (l[0] == 'S') o.keep_going.source != .unset and !o.keep_going.value else on: {
            const f = @field(o, l[1]);
            break :on if (@TypeOf(f) == bool) f else if (@TypeOf(f.value) == bool) f.value else (f.value orelse false);
        };
        if (on) try out.append(g, l[0]);
    }
    for (o.include_dirs.items) |d| try flag(g, &out, " -I", d);
    if (o.jobs.value) |j| {
        if (j == 0) try out.appendSlice(g, " -j") else try out.print(g, " -j{d}", .{j});
    }
    if (o.load) |l| try out.print(g, " -l{d}", .{l});
    if (o.sync_word) |w| try flag(g, &out, " -O", w);
    for (o.debug_words.items) |w| try flag(g, &out, " --debug=", w);
    if (o.jobserver_auth) |w| if (all) try flag(g, &out, " --jobserver-auth=", w);
    if (o.trace) try out.appendSlice(g, " --trace");
    if (o.print_dir.value == false) try out.appendSlice(g, " --no-print-directory");
    if (o.silent.source != .unset and !o.silent.value) try out.appendSlice(g, " --no-silent");
    if (o.warn_undefined) try out.appendSlice(g, " --warn-undefined-variables");
    if (o.sync_mutex) |w| if (all) try flag(g, &out, " --sync-mutex=", w);
    if (o.shuffle_word) |w| try flag(g, &out, " --shuffle=", w);

    var mflags: List = .empty;
    defer mflags.deinit(g);
    if (out.items.len > 0 and out.items[0] != ' ') try mflags.append(g, '-');
    try mflags.appendSlice(g, text.trimLeft(out.items));
    _ = try vars.defineGlobal(m, "MFLAGS", mflags.items, .env, true);

    if (o.evals.items.len > 0) {
        var e: List = .empty;
        defer e.deinit(g);
        for (o.evals.items, 0..) |w, i| {
            if (i > 0) try e.append(g, ' ');
            try flag(g, &e, "--eval=", w);
        }
        _ = try vars.defineGlobal(m, "-*-eval-flags-*-", e.items, .automatic, false);
        try out.appendSlice(g, " $(-*-eval-flags-*-)");
    }
    const own = m.global.set.get("MAKEOVERRIDES");
    if (m.overrides.items.len > 0 or (own != null and own.?.value.items.len > 0)) {
        var c: List = .empty;
        defer c.deinit(g);
        var i = m.overrides.items.len;
        while (i > 0) {
            i -= 1;
            const v = m.global.set.get(m.overrides.items[i]) orelse continue;
            if (v.origin != .command) {
                // `override` in a makefile does not change what other makes are told.
                const kept = m.override_text.get(v.name) orelse continue;
                if (c.items.len > 0) try c.append(g, ' ');
                try c.appendSlice(g, kept);
                continue;
            }
            const start = c.items.len;
            if (start > 0) try c.append(g, ' ');
            const from = c.items.len;
            try text.quoteFlag(g, &c, v.name);
            try c.appendSlice(g, if (v.recursive) "=" else ":=");
            try text.quoteFlag(g, &c, v.value.items);
            try m.override_text.put(g, try m.arena().dupe(u8, v.name), try m.arena().dupe(u8, c.items[from..]));
        }
        _ = try vars.defineGlobal(m, "-*-command-variables-*-", c.items, .automatic, true);
        if (m.global.set.get("MAKEOVERRIDES") == null)
            (try vars.defineGlobal(m, "MAKEOVERRIDES", "${-*-command-variables-*-}", .env, true)).exported = .no;
        const x = try vars.valueOf(m, "MAKEOVERRIDES");
        defer g.free(x);
        if (x.len > 0) try out.appendSlice(g, " -- $(MAKEOVERRIDES)");
    }
    const set = &m.global.set;
    const v = set.get("MAKEFLAGS") orelse try vars.create(m, set, "MAKEFLAGS", .file, true);
    try vars.setValue(m, v, out.items);
    v.recursive = true;
    v.origin = if (o.env_overrides) .env_override else .file;
    if (v.exported == .unset) v.exported = .yes;
}
fn flag(g: std.mem.Allocator, out: *List, name: []const u8, value: []const u8) Error!void {
    try out.appendSlice(g, name);
    try text.quoteFlag(g, out, value);
}

/// What a program that is no make is told: with a pipe, that there are no job slots for it.
pub fn withoutJobs(m: *Make, val: *List) Error!void {
    const auth = m.opt.jobserver_auth orelse return;
    if (std.mem.startsWith(u8, auth, "fifo:")) return;
    const at = std.mem.indexOf(u8, val.items, " -- ") orelse val.items.len;
    try val.insertSlice(m.gpa, at, " --jobserver-auth=-2,-2");
}

test help_text {
    var it = std.mem.splitScalar(u8, help_text, '\n');
    while (it.next()) |l| try std.testing.expect(l.len <= 80);
}
