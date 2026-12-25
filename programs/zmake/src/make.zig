//! The state of one run of make, and its messages.
const std = @import("std");
const Allocator = std.mem.Allocator;
const sysm = @import("sys.zig");
const mem = @import("mem.zig");
const text = @import("text.zig");
const vars = @import("vars.zig");
const files = @import("files.zig");
const options = @import("options.zig");
const job = @import("job.zig");
const dirs = @import("dirs.zig");
const read = @import("read.zig");
const List = text.List;

pub const version = "4.4.1";

pub const Error = error{
    OutOfMemory,
    /// Something is nested deeper than the native stack allows.
    TooDeep,
    /// A message was printed; exit with 2.
    Fatal,
    /// A signal that ends programs came.
    Signal,
    /// Leave now with `Make.exit_code`.
    Exit,
};

pub const Loc = struct {
    file: []const u8 = "",
    line: usize = 0,

    pub const builtin: Loc = .{ .file = "<builtin>" };
    pub fn known(l: Loc) bool {
        return l.file.len > 0;
    }
};

/// Where the output of one job is held back until the job is complete.
pub const Held = struct {
    out: sysm.Fd = -1,
    err: sysm.Fd = -1,
    /// The standard output and error are the same file, so one is held for both.
    same: bool = false,
};

const Grave = union(enum) { value: List, variable: *vars.Var };

pub const Make = struct {
    sys: *const sysm.Sys,
    gpa: Allocator,
    /// For what lives as long as the run.
    arena_state: std.heap.ArenaAllocator,
    guard: mem.Guard,

    program: []const u8 = "make",
    /// How this program was called.
    argv0: []const u8 = "make",
    argv: []const [:0]const u8 = &.{},
    environ: []const [*:0]const u8 = &.{},
    env_shell: ?[]const u8 = null,
    level: usize = 0,
    restarts: usize = 0,
    cwd: []const u8 = "",
    tmp_dir: ?[]const u8 = null,
    start_cwd: []const u8 = "",
    stdin_file: ?[]const u8 = null,
    env_makeflags: ?[]const u8 = null,
    /// -j stands on the command line of this make.
    own_jobs: bool = false,
    no_makefile: bool = false,
    /// The goals are being updated.
    finishing: bool = false,
    signalled: bool = false,
    exit_code: u8 = 0,

    opt: options.Options = .{},
    /// Names of the variables of the command line, in order, and how other makes get them.
    overrides: std.ArrayList([]const u8) = .empty,
    override_text: std.StringHashMapUnmanaged([]const u8) = .empty,
    flags_busy: bool = false,
    jobs_ready: bool = false,
    /// The options are read: messages may name the directory.
    ready: bool = false,

    global: vars.Scope = .{},
    scope: *vars.Scope = undefined,
    export_all: bool = false,
    pattern_vars: std.ArrayList(files.PatternVar) = .empty,
    /// Expansions under way. Values replaced meanwhile are kept until there is none.
    depth: usize = 0,
    graves: std.ArrayList(Grave) = .empty,
    /// Memory of searches that are over, for the next.
    scratch: std.ArrayList(std.heap.ArenaAllocator) = .empty,
    listings: @import("dirs.zig").Listings = .{},
    /// The most arguments of the `$(call)`s under way.
    call_args: usize = 0,
    /// The environment of a `$(shell)` is being made.
    env_depth: usize = 0,

    recipe_prefix: u8 = '\t',
    posix: bool = false,
    second_expansion: bool = false,
    one_shell: bool = false,
    /// The place being read, or whose recipe or variable is expanded.
    loc: Loc = .{},
    /// Where the variable whose value is being expanded was defined.
    var_loc: Loc = .{},
    reader: ?*read.Reader = null,
    include_depth: usize = 0,
    include_dirs: std.ArrayList([]const u8) = .empty,
    makefiles: std.ArrayList(files.Goal) = .empty,

    files: files.Table = .empty,
    rules: std.ArrayList(*files.Rule) = .empty,
    rule_index: std.StringHashMapUnmanaged(*files.Rule) = .empty,
    /// All makefiles are read: `$(eval)` may no longer add rules.
    rules_closed: bool = false,
    default_file: ?*files.File = null,
    /// Elements of .LIBPATTERNS that were complained about.
    bad_patterns: std.StringHashMapUnmanaged(void) = .empty,
    not_parallel: bool = false,
    ignore_all: bool = false,
    silent_all: bool = false,
    delete_on_error: bool = false,
    all_secondary: bool = false,
    no_intermediates: bool = false,
    clock_skew: bool = false,

    vpaths: dirs.Vpaths = .{},

    jobs: job.Jobs = .{},
    reaped: std.ArrayList(sysm.Wait) = .empty,
    commands_started: usize = 0,
    remaking_makefiles: bool = false,
    considered: u32 = 0,
    /// The goal that is being updated.
    goal: ?*files.Goal = null,

    held: ?*Held = null,
    /// What is printed while makefiles are read, under -Oline and -Otarget.
    early: Held = .{},
    entered: bool = false,
    write_failed: bool = false,
    /// What is left of the work an embedder allows; a makefile can run without end.
    steps: ?u64 = null,

    pub fn tick(m: *Make) Error!void {
        const n = m.steps orelse return;
        if (n == 0) return m.fatal(m.loc, "too much work", .{});
        m.steps = n - 1;
    }

    pub fn arena(m: *Make) Allocator {
        return m.arena_state.allocator();
    }

    /// Temporary memory; give it back with `done`.
    pub fn temporary(m: *Make) std.heap.ArenaAllocator {
        return m.scratch.pop() orelse .init(m.gpa);
    }

    pub fn done(m: *Make, tmp: *std.heap.ArenaAllocator) void {
        if (m.scratch.items.len < 16 and tmp.reset(.{ .retain_with_limit = 1 << 20 }))
            if (m.scratch.append(m.gpa, tmp.*)) |_| return else |_| {};
        tmp.deinit();
    }

    pub fn bury(m: *Make, value: *List) Error!void {
        if (value.capacity == 0) return;
        if (m.depth == 0) value.deinit(m.gpa) else try m.graves.append(m.gpa, .{ .value = value.* });
        value.* = .empty;
    }
    pub fn clearGraves(m: *Make) void {
        for (m.graves.items) |*g| switch (g.*) {
            .value => |*v| v.deinit(m.gpa),
            .variable => |v| vars.free(m, v),
        };
        m.graves.clearRetainingCapacity();
    }

    /// For errors in the text being expanded.
    pub fn place(m: *const Make) Loc {
        return if (m.var_loc.known()) m.var_loc else m.loc;
    }

    // ---- Output ----

    pub fn writeAll(m: *Make, fd: sysm.Fd, bytes: []const u8) void {
        var rest = bytes;
        while (rest.len > 0) {
            const n = m.sys.write(fd, rest) catch |e| {
                if (e == error.Intr) continue;
                if (e == error.Again) {
                    _ = m.sys.pause(-1, 10);
                    continue;
                }
                if (fd == 1) m.write_failed = true;
                return;
            };
            if (n == 0) return;
            rest = rest[n..];
        }
    }
    pub fn put(m: *Make, err: bool, bytes: []const u8) void {
        if (m.held) |h| {
            if (!err or h.same) {
                if (h.out >= 0) return m.writeAll(h.out, bytes);
            } else if (h.err >= 0) return m.writeAll(h.err, bytes);
        }
        m.writeAll(if (err) 2 else 1, bytes);
    }

    fn emit(m: *Make, err: bool, loc: Loc, comptime before: []const u8, comptime fmt: []const u8, args: anytype, comptime after: []const u8) void {
        var out: List = .empty;
        defer out.deinit(m.gpa);
        m.format(&out, loc, before ++ fmt ++ after ++ "\n", args) catch {
            // Too little memory for the text: the format alone still tells what it is about.
            m.put(err, before ++ fmt ++ after ++ "\n");
            return;
        };
        m.put(err, out.items);
    }
    fn format(m: *Make, out: *List, loc: Loc, comptime fmt: []const u8, args: anytype) !void {
        if (!loc.known()) {
            try out.appendSlice(m.gpa, m.program);
            if (m.level > 0) try out.print(m.gpa, "[{d}]", .{m.level});
            try out.appendSlice(m.gpa, ": ");
        } else if (text.eql(loc.file, Loc.builtin.file)) {
            try out.print(m.gpa, "{s}: ", .{loc.file});
        } else try out.print(m.gpa, "{s}:{d}: ", .{ loc.file, loc.line });
        try out.print(m.gpa, fmt, args);
    }

    pub fn say(m: *Make, comptime fmt: []const u8, args: anytype) void {
        m.enter();
        m.emit(false, .{}, "", fmt, args, "");
    }
    pub fn warn(m: *Make, loc: Loc, comptime fmt: []const u8, args: anytype) void {
        m.enter();
        m.emit(true, loc, "", fmt, args, "");
    }
    pub fn fatal(m: *Make, loc: Loc, comptime fmt: []const u8, args: anytype) Error {
        m.enter();
        m.emit(true, loc, "*** ", fmt, args, ".  Stop.");
        return error.Fatal;
    }
    /// Text without the program's name in front.
    pub fn print(m: *Make, comptime fmt: []const u8, args: anytype) Error!void {
        m.enter();
        var out: List = .empty;
        defer out.deinit(m.gpa);
        try out.print(m.gpa, fmt, args);
        m.put(false, out.items);
    }

    /// `Entering directory`, before the first output.
    pub fn enter(m: *Make) void {
        if (m.entered or !m.opt.announceDirectory(m)) return;
        // It goes in front when what is held back is printed.
        if (m.held != null and m.opt.sync != .recurse) return;
        m.entered = true;
        const h = m.held;
        m.held = null;
        defer m.held = h;
        m.emit(false, .{}, "", "Entering directory '{s}'", .{m.cwd}, "");
    }
    pub fn leave(m: *Make) void {
        if (!m.entered) return;
        m.emit(false, .{}, "", "Leaving directory '{s}'", .{m.cwd}, "");
        m.entered = false;
    }

    /// Its failure is no error and gives no message: it is made for `-include`.
    pub fn isOptional(m: *const Make, f: *const files.File) bool {
        return m.remaking_makefiles and f.optional;
    }

    pub fn isSilent(m: *const Make) bool {
        return m.opt.silent.value or m.silent_all;
    }

    pub fn debugOn(m: *Make, comptime kind: std.meta.FieldEnum(options.Debug)) bool {
        // The makefiles are made without comment unless that is asked for.
        if (m.remaking_makefiles and !m.opt.debug.makefile) return false;
        return @field(m.opt.debug, @tagName(kind));
    }
    /// A line of `--debug`, indented by depth.
    pub fn trace(m: *Make, comptime kind: std.meta.FieldEnum(options.Debug), depth: usize, comptime fmt: []const u8, args: anytype) void {
        if (!m.debugOn(kind)) return;
        m.enter();
        var out: List = .empty;
        defer out.deinit(m.gpa);
        out.appendNTimes(m.gpa, ' ', @min(depth, 200)) catch return;
        out.print(m.gpa, fmt ++ "\n", args) catch return;
        m.put(false, out.items);
    }

    /// Where temporary files go.
    pub fn tmpDir(m: *Make) []const u8 {
        if (m.tmp_dir) |d| return d;
        var bad: ?[]const u8 = null;
        for ([_][]const u8{ "MAKE_TMPDIR=", "TMPDIR=" }) |n| for (m.environ) |e| {
            const s = std.mem.span(e);
            if (!std.mem.startsWith(u8, s, n) or s.len == n.len) continue;
            const p = s[n.len.. :0];
            const why: sysm.Error = if (m.sys.stat(p, true)) |st| (if (st.kind == .dir) {
                m.tmp_dir = p;
                return p;
            } else error.NotDir) else |x| x;
            m.warn(.{}, "{s} value {s}: {s}", .{ n[0 .. n.len - 1], p, sysm.message(why) });
            bad = p;
        };
        if (bad != null) m.warn(.{}, "using default temporary directory '/tmp'", .{});
        m.tmp_dir = "/tmp";
        return "/tmp";
    }

    pub fn path(m: *Make, s: []const u8) Error![:0]u8 {
        return m.gpa.dupeSentinel(u8, s, 0);
    }
};
