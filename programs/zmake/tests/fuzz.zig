//! Hostile input: makefiles made of the language's own tokens, damaged versions of real ones,
//! and noise, run in this process on a system that does nothing. No input may panic, use
//! memory that was given back, or run without end.
const std = @import("std");
const zmake = @import("zmake");
const options = @import("options");
const sysm = zmake.sys;
const Make = zmake.Make;

const goldens = @embedFile("goldens.txt");
const memory = 64 << 20;

const fake = struct {
    var makefile: []const u8 = "";
    var at: usize = 0;
    var pid: i32 = 100;
    var ended: i32 = 100;

    fn read(fd: i32, b: []u8) sysm.Error!usize {
        const s = if (fd == 10) makefile else "one two\nx = 1\na: b ; c\n";
        const rest = s[@min(at, s.len)..];
        const n = @min(b.len, rest.len);
        @memcpy(b[0..n], rest[0..n]);
        at += n;
        return n;
    }
    fn write(_: i32, b: []const u8) sysm.Error!usize {
        return b.len;
    }
    fn open(p: [:0]const u8, o: sysm.Open, _: u32) sysm.Error!i32 {
        at = 0;
        if (std.mem.endsWith(u8, p, "Makefile")) return 10;
        if (o.create) return 21;
        return switch (p.len % 4) {
            0 => error.NoEnt,
            1 => error.Access,
            else => 20,
        };
    }
    fn fdNothing(_: i32) void {}
    fn pipe() sysm.Error![2]i32 {
        at = 0;
        return .{ 22, 23 };
    }
    fn fdOk(_: i32) sysm.Error!void {}
    fn fstat(_: i32) sysm.Error!sysm.Stat {
        return node("abc");
    }
    fn lock(_: i32, _: bool) void {}
    fn isatty(_: i32) bool {
        return false;
    }
    fn ttyName(_: i32, _: []u8) ?[]const u8 {
        return null;
    }
    fn spawn(s: *const sysm.Spawn) sysm.Error!i32 {
        started += 1;
        if (s.argv.len % 5 == 4) return error.NoEnt;
        pid += 1;
        return pid;
    }
    fn exec(_: *const sysm.Spawn) sysm.Error {
        return error.NoEnt;
    }
    fn exit(_: u8) noreturn {
        @panic("make left its process");
    }
    fn wait(_: bool) sysm.Error!?sysm.Wait {
        if (ended == pid) return error.Child;
        ended += 1;
        return .{ .pid = ended, .status = if (@rem(ended, 7) == 0) .{ .signaled = .{ .sig = 11, .core = true } } else .{ .exited = if (@rem(ended, 5) == 0) 1 else 0 } };
    }
    fn pause(_: i32, _: i32) bool {
        return true;
    }
    fn kill(_: i32, _: u8) void {}
    fn nothing() void {}
    fn signalName(_: u8) []const u8 {
        return "Fault";
    }
    fn getpid() i32 {
        return 5;
    }
    fn chdir(_: [:0]const u8) sysm.Error!void {}
    fn getcwd(b: []u8) sysm.Error![]const u8 {
        @memcpy(b[0..2], "/w");
        return b[0..2];
    }
    fn node(p: []const u8) sysm.Stat {
        const h = std.hash.Wyhash.hash(1, p);
        return .{ .kind = if (h % 7 == 0) .dir else .file, .mode = 0o755, .size = 9, .dev = 1, .ino = h, .mtime = @intCast(1_700_000_000_000_000_000 + h % 1000) };
    }
    fn stat(p: [:0]const u8, _: bool) sysm.Error!sysm.Stat {
        return if (std.hash.Wyhash.hash(0, p) % 2 == 0) error.NoEnt else node(p);
    }
    fn readlink(_: [:0]const u8, b: []u8) sysm.Error![]const u8 {
        b[0] = 'l';
        return b[0..1];
    }
    fn listDir(_: [:0]const u8, ctx: *anyopaque, each: *const fn (*anyopaque, []const u8) void) sysm.Error!void {
        for ([_][]const u8{ ".", "..", "a.c", "b.c", "b*c", ".h", "[x]", "\xff%", "a b" }) |n| each(ctx, n);
    }
    fn pathOk(_: [:0]const u8) sysm.Error!void {}
    fn homeOf(user: []const u8, b: []u8) ?[]const u8 {
        if (user.len > 1) return null;
        b[0] = '/';
        return b[0..1];
    }
    fn now() i64 {
        return 1_700_000_000_000_000_500;
    }
    fn load() ?f64 {
        return 1;
    }
    fn random() u64 {
        return 4;
    }

    const table: sysm.Sys = .{
        .read = read,
        .write = write,
        .open = open,
        .close = fdNothing,
        .pipe = pipe,
        .setNonblock = fdNothing,
        .rewind = fdOk,
        .truncate = fdOk,
        .fstat = fstat,
        .lock = lock,
        .isatty = isatty,
        .ttyName = ttyName,
        .spawn = spawn,
        .exec = exec,
        .exit = exit,
        .raise = exit,
        .wait = wait,
        .pause = pause,
        .kill = kill,
        .catchSignals = nothing,
        .signalName = signalName,
        .getpid = getpid,
        .chdir = chdir,
        .getcwd = getcwd,
        .stat = stat,
        .readlink = readlink,
        .listDir = listDir,
        .unlink = pathOk,
        .mkfifo = pathOk,
        .touch = pathOk,
        .homeOf = homeOf,
        .now = now,
        .loadAverage = load,
        .random = random,
        .host = "fuzz",
        .sig_term = 15,
    };
};

const tokens = [_][]const u8{
    "\n",                   "\n",                "\n",           "\n\t",             "\n\t@",             "\n\t-",          "\n\t+",        " ",
    " ",                    " ",                 ":",            "::",               ": ",                "&:",             "; ",           "|",
    "=",                    ":=",                "+=",           "?=",               "!=",                ":::=",           "$",            "$$",
    "$(",                   "${",                ")",            "}",                ",",                 "%",              "\\",           "\\\n",
    "#",                    "a",                 "b",            "c.o",              "a.c",               "%.o",            "%.c",          "x",
    "lib(m)",               "((",                "-lfoo",        "*",                "?",                 "[a-",            "~",            "./",
    "../",                  "/",                 "$@",           "$<",               "$^",                "$+",             "$?",           "$|",
    "$*",                   "$(@D)",             "$(^F)",        "$(x)",             "$(x:a=b)",          "$(x:%.c=%.o)",   "$1",           "all: a b\n",
    "ifeq (a,b)\n",         "ifneq 'a' \"b\"\n", "ifdef x\n",    "ifndef x\n",       "else\n",            "else ifdef x\n", "endif\n",      "define x\n",
    "define x =\n",         "endef\n",           "undefine x\n", "override ",        "export ",           "unexport ",      "private ",     "include ",
    "-include ",            "vpath ",            "VPATH = ",     "MAKEFLAGS += ",    "-k",                "-j9",            "-n",           ".PHONY: ",
    ".SECONDARY: ",         ".INTERMEDIATE: ",   ".PRECIOUS: ",  ".SUFFIXES: ",      ".SECONDEXPANSION:", ".ONESHELL:",     ".POSIX:",      ".NOTPARALLEL:",
    ".DELETE_ON_ERROR:",    ".DEFAULT: ;",       ".WAIT",        ".RECIPEPREFIX = ", ".DEFAULT_GOAL = ",  "SHELL = ",       "$(subst ",     "$(patsubst ",
    "$(strip ",             "$(findstring ",     "$(filter ",    "$(filter-out ",    "$(sort ",           "$(word ",        "$(wordlist ",  "$(words ",
    "$(firstword ",         "$(lastword ",       "$(dir ",       "$(notdir ",        "$(suffix ",         "$(basename ",    "$(addsuffix ", "$(addprefix ",
    "$(join ",              "$(wildcard ",       "$(realpath ",  "$(abspath ",       "$(if ",             "$(or ",          "$(and ",       "$(intcmp ",
    "$(foreach x,",         "$(let x y,",        "$(file >",     "$(file <",         "$(call ",           "$(value ",       "$(eval ",      "$(origin ",
    "$(flavor ",            "$(shell ",          "$(info ",      "$(warning ",       "$(error ",          "1",              "0",            "-1",
    "99999999999999999999", "\r\n",              "\x00",         "\x7f",             "\xff",              "'",              "\"",           "`",
};

const flags = [_][]const u8{ "-k", "-n", "-j3", "-r", "-R", "-t", "-q", "-B", "-i", "-p", "-d", "-Otarget", "-Oline", "-w", "-e", "-W", "a", "b", "x=$(y)", "y:=$x", "--trace", "--warn-undefined-variables", "--shuffle", "-l2", "-L", "-S", "--eval=c:;d", "-o", "%.o", "lib(m)", "-", "-I", "", "-fa", "-f", "-C" };

/// The makefile of a recorded script.
fn recorded(r: std.Random) []const u8 {
    while (true) {
        const mark = "<<'X'\n";
        const near = std.mem.indexOfPos(u8, goldens, r.uintLessThan(usize, goldens.len), mark) orelse continue;
        const from = near + mark.len;
        return goldens[from .. std.mem.indexOfPos(u8, goldens, from, "\nX\n").? + 1];
    }
}

fn make(r: std.Random, out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    out.clearRetainingCapacity();
    switch (r.uintLessThan(u8, 8)) {
        0...2 => for (0..r.uintLessThan(usize, 50)) |_| try out.appendSlice(gpa, tokens[r.uintLessThan(usize, tokens.len)]),
        3...6 => {
            for (0..r.intRangeAtMost(usize, 1, 2)) |_| try out.appendSlice(gpa, recorded(r));
            for (0..r.uintLessThan(usize, 8)) |_| {
                const at = r.uintLessThan(usize, out.items.len);
                switch (r.uintLessThan(u8, 4)) {
                    0 => _ = out.orderedRemove(at),
                    1 => out.items[at] = r.int(u8),
                    else => try out.insertSlice(gpa, at, tokens[r.uintLessThan(usize, tokens.len)]),
                }
            }
        },
        else => for (0..r.uintLessThan(usize, 60)) |_| try out.append(gpa, r.int(u8)),
    }
}

/// Commands started: a fuzzer whose makefiles all fail to parse shows nothing.
var started: u64 = 0;

var pages: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

fn run(makefile: []const u8, argv: []const [:0]const u8, steps: u64) !u8 {
    defer _ = pages.reset(.{ .retain_with_limit = memory });
    // Overwrites what is given back, so its use shows.
    var checked: std.heap.DebugAllocator(.{ .stack_trace_frames = 0, .thread_safe = false }) = .{ .backing_allocator = pages.allocator() };
    var limited: zmake.mem.Limited = .{ .child = checked.allocator(), .limit = memory };
    fake.makefile = makefile;
    fake.ended = fake.pid;
    const gpa = limited.allocator();
    const m = try pages.allocator().create(Make);
    m.* = .{
        .sys = &fake.table,
        .gpa = gpa,
        .arena_state = .init(gpa),
        .guard = .init(2 << 20),
        .argv = argv,
        .environ = &.{ "PATH=/bin:", "HOME=/h", "x=env", "MAKELEVEL=1" },
        .steps = steps,
    };
    return zmake.run.runMake(m);
}

fn session(seed: u64, count: usize) !void {
    started = 0;
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var words: std.heap.ArenaAllocator = .init(gpa);
    defer words.deinit();
    for (0..count) |k| {
        try make(r, &text, gpa);
        _ = words.reset(.retain_capacity);
        var argv: std.ArrayList([:0]const u8) = .empty;
        try argv.append(words.allocator(), "make");
        if (r.boolean()) for (0..r.uintLessThan(usize, 5)) |_|
            try argv.append(words.allocator(), try words.allocator().dupeSentinel(u8, flags[r.uintLessThan(usize, flags.len)], 0));
        if (options.verbose) std.debug.print("seed {d}, makefile {d}: {f}\n", .{ seed, k, std.ascii.hexEscape(text.items, .lower) });
        _ = try run(text.items, argv.items, 3000);
    }
    try std.testing.expect(started > count / 10);
}

test "hostile makefiles, seed 1" {
    try session(1 + options.seed, options.makefiles);
}
test "hostile makefiles, seed 2" {
    try session(2 + options.seed, options.makefiles);
}
test "hostile makefiles, seed 3" {
    try session(3 + options.seed, options.makefiles);
}

test "a value replaced while it is expanded stays readable" {
    const tail = "0123456789012345678901234567890123456789012345678901234567890123456789";
    try std.testing.expectEqual(0, try run("f = $(eval f := other)$(words a b) " ++ tail ++ "\nx := $(f)\n$(if $(filter " ++ tail ++ ",$x),,$(error lost: $x))\nall:;\n", &.{"make"}, 3000));
}

/// So many steps that depth and memory are what ends these, not the count.
const many = 100_000;

test "deep nesting is an error, not a crash" {
    const gpa = std.testing.allocator;
    for ([_][3][]const u8{
        .{ "x := ", "$(", ")" },          .{ "x := ", "$(if a,", ")" },  .{ "", "$(eval ", ")" },     .{ "", "ifdef x\n", "endif\n" },
        .{ "", "define x\n", "endef\n" }, .{ "a: ", "l(", ")" },         .{ "x := ", "${x:", "=a}" }, .{ "", "$(foreach a,b,", ")" },
        .{ "a:;", "$(call a,", ")" },     .{ "x := ", "$(shell ", ")" }, .{ "", "a: ", "" },          .{ "x = ", "\\\n", "" },
    }) |x| {
        var s: std.ArrayList(u8) = .empty;
        defer s.deinit(gpa);
        try s.appendSlice(gpa, x[0]);
        for (0..20_000) |_| try s.appendSlice(gpa, x[1]);
        try s.appendSlice(gpa, "x");
        for (0..20_000) |_| try s.appendSlice(gpa, x[2]);
        _ = try run(s.items, &.{"make"}, many);
    }
    // A chain of prerequisites, and of variables.
    var s: std.ArrayList(u8) = .empty;
    defer s.deinit(gpa);
    for (0..6_000) |k| try s.print(gpa, "t{d}: t{d}\n", .{ k, k + 1 });
    try std.testing.expectEqual(2, try run(s.items, &.{ "make", "-r" }, many));
    s.clearRetainingCapacity();
    for (0..20_000) |k| try s.print(gpa, "v{d} = $(v{d})\n", .{ k, k + 1 });
    try s.appendSlice(gpa, "x := $(v0)\n");
    try std.testing.expectEqual(2, try run(s.items, &.{"make"}, many));
    // Recursion and growth that only running makes.
    for ([_][]const u8{
        "f = $(call f,x$1)\nx := $(call f)",       "include Makefile",                        "f = $(eval $(f))\n$(f)",      "x = $(shell $(x))\nexport x\na:;b",
        "%: %.a ; b\n%.a: %.b ; c\n%: %x ; d\na:", "f = $(call f,$1$1)\nx := $(call f,xxxx)", "x = a$(x:a=$(x))\ny := $(x)", "%:: %.x; a\n%.x: %.y\n\tb\n%.y: % ; c\nall: q",
    }) |t| _ = try run(t, &.{"make"}, many);
    s.clearRetainingCapacity();
    try s.appendSlice(gpa, "x := aaaaaaaa\n");
    for (0..60) |_| try s.appendSlice(gpa, "x := $(x)$(x)\n");
    _ = try run(s.items, &.{"make"}, many);
}
