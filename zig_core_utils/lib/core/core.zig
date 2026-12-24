//! Shared foundation of the core utilities. No libc on Linux; see GUIDE.md.
//!
//! A utility is `pub fn main(i: core.Init) u8 { return core.start(i, "ls", help, run); }`
//! with `fn run(args: []const []const u8) u8`. It writes to `core.out`, reports
//! problems with `core.warn` / `core.fail` / `core.die`, and returns its status.

const std = @import("std");
const builtin = @import("builtin");

pub const errno = @import("errno.zig");
pub const sys = @import("sys.zig");
pub const quote = @import("quote.zig");
pub const opts = @import("opts.zig");
pub const users = @import("users.zig");
pub const time = @import("time.zig");
pub const date = @import("date.zig");
pub const proc = @import("proc.zig");
pub const mode = @import("mode.zig");
pub const size = @import("size.zig");
pub const input = @import("input.zig");
pub const remove = @import("remove.zig");
pub const moved = @import("moved.zig");
pub const attrs = @import("attrs.zig");
pub const copy = @import("copy.zig");
pub const glob = @import("glob.zig");
pub const vercmp = @import("vercmp.zig");
pub const ls = @import("ls.zig");
pub const regex = @import("regex.zig");
pub const perl = @import("perl.zig");
pub const procfs = @import("procfs.zig");
pub const text = @import("text.zig");
pub const scan = @import("scan.zig");
pub const fs = @import("fs.zig");
pub const digest = @import("digest.zig");
pub const Out = @import("out.zig").Out;
pub const Error = sys.Error;

pub const Init = std.process.Init.Minimal;

/// Options every utility's root file re-exports as `std_options`. The segfault
/// handler and its signal stack would add start-up system calls and libc-like
/// unwinding for no benefit here.
pub const std_options: std.Options = .{ .signal_stack_size = null, .enable_segfault_handler = false };

/// The name this program was run as, without directories.
pub var name: []const u8 = "?";
/// Text for --help.
var help_text: []const u8 = "";
/// Environment in the form exec wants.
pub var environ: [:null]const ?[*:0]const u8 = &.{};

/// Memory that lives until exit. Backed by whole pages from the kernel.
var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
pub var arena: std.mem.Allocator = undefined;

/// Present in every utility on this foundation; stdbuf looks for it.
pub const stdbuf_marker = "zig-forge: _STDBUF_O sets the buffering of standard output";

var out_buf: [32768]u8 = undefined;
var err_buf: [2048]u8 = undefined;
var out_state: Out = .{ .fd = 1, .w = undefined };
var err_state: Out = .{ .fd = 2, .w = undefined };
/// Standard output.
pub const out: *Out = &out_state;
/// Exit status for a failed write to standard output; ls, sort and others use 2.
pub var write_error_status: u8 = 1;
/// True when the locale's character set is UTF-8.
pub var utf8: bool = false;

pub fn start(i: Init, comptime default_name: []const u8, comptime help_msg: []const u8, comptime run: fn ([]const []const u8) u8) u8 {
    if (sys.is_linux and builtin.link_libc) @compileError("a converted utility must not link libc on Linux");
    sys.holdStandard();
    out_state = .init(1, &out_buf);
    err_state = .init(2, &err_buf);
    arena = arena_state.allocator();
    help_text = help_msg;
    environ = @ptrCast(i.environ.block.slice);
    const v = i.args.vector;
    const args = alloc([]const u8, v.len);
    for (v, args) |a, *s| s.* = std.mem.span(a);
    name = if (args.len > 0) basename(args[0]) else default_name;
    if (name.len == 0) name = default_name;
    utf8 = localeIsUtf8();
    std.mem.doNotOptimizeAway(@as([*]const u8, stdbuf_marker));
    // Standard error needs nothing: each message is sent as soon as it is complete.
    if (getenv("_STDBUF_O")) |m| if (m.len > 0) out.setMode(m, arena);
    return finish(run(if (args.len > 0) args[1..] else args));
}

/// Environment of the test runner.
pub fn getenvTest(key: []const u8) ?[]const u8 {
    const v = std.testing.environ.getPosix(key) orelse return null;
    return v;
}

fn basename(p: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, p, '/')) |k| p[k + 1 ..] else p;
}

/// The value of LC_ALL, else the category, else LANG names UTF-8.
fn localeIsUtf8() bool {
    for ([_][]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |k| {
        const v = getenv(k) orelse continue;
        if (v.len == 0) continue;
        // macOS takes the name of the character set alone.
        const dot = std.mem.indexOfScalar(u8, v, '.') orelse
            return !sys.is_linux and std.ascii.eqlIgnoreCase(v, "UTF-8");
        const cs = v[dot + 1 ..];
        return std.ascii.startsWithIgnoreCase(cs, "utf-8") or std.ascii.startsWithIgnoreCase(cs, "utf8");
    }
    return false;
}

/// Flush standard output and settle the exit status.
pub fn finish(status: u8) u8 {
    out.flush();
    if (out.err) |e| {
        out.err = null;
        warn("write error: {s}", .{errno.message(e)});
        return if (status == 0) write_error_status else status;
    }
    return status;
}

/// Called once before the program ends early, also when memory runs out: to clear away
/// what is unfinished. It must not need memory.
pub var at_exit: ?*const fn () void = null;

/// Flush and leave.
pub fn exit(status: u8) noreturn {
    if (at_exit) |f| {
        at_exit = null;
        f();
    }
    sys.exit(finish(status));
}

pub fn getenv(key: []const u8) ?[]const u8 {
    for (environ) |e| {
        const s = std.mem.span(e.?);
        if (s.len > key.len and s[key.len] == '=' and std.mem.startsWith(u8, s, key)) return s[key.len + 1 ..];
    }
    return null;
}

// ── Messages ────────────────────────────────────────────────────────────────

pub fn errOut() *Out {
    err_state.line_buffered = true;
    return &err_state;
}

/// "name: message" on standard error, after pending output so the order is right.
pub fn warn(comptime fmt: []const u8, args: anytype) void {
    out.flush();
    err_state.line_buffered = false;
    err_state.print("{s}: " ++ fmt ++ "\n", .{name} ++ args);
    err_state.flush();
}

var told_unflushed = false;

/// Say, once in a run, that the names in a folder may not survive a loss of power.
pub fn unflushed(path: []const u8) void {
    if (told_unflushed) return;
    told_unflushed = true;
    warn("warning: folder {f} cannot be flushed to the disk; if the power fails soon, files just moved or made there may be missing or have a temporary name", .{q(path)});
}

/// "name: message: reason".
pub fn fail(e: anyerror, comptime fmt: []const u8, args: anytype) void {
    warn(fmt ++ ": {s}", args ++ .{errno.message(e)});
}

pub fn die(status: u8, comptime fmt: []const u8, args: anytype) noreturn {
    warn(fmt, args);
    exit(status);
}

pub fn dieErr(status: u8, e: anyerror, comptime fmt: []const u8, args: anytype) noreturn {
    fail(e, fmt, args);
    exit(status);
}

/// "Try 'name --help' ..." and exit.
pub fn usage(status: u8) noreturn {
    out.flush();
    errOut().print("Try '{s} --help' for more information.\n", .{name});
    sys.exit(status);
}

/// Report a usage error, then point at --help.
pub fn usageErr(status: u8, comptime fmt: []const u8, args: anytype) noreturn {
    warn(fmt, args);
    usage(status);
}

pub fn help() noreturn {
    out.write(help_text);
    exit(0);
}

pub fn version() noreturn {
    out.print("{s} (zig-forge core utilities)\n", .{name});
    exit(0);
}

/// A name formatted for a message; use with "{f}".
pub const Quoted = struct {
    s: []const u8,
    style: quote.Style,

    pub fn format(x: Quoted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const Sink = struct {
            w: *std.Io.Writer,
            pub fn byte(k: *@This(), c: u8) void {
                k.w.writeByte(c) catch {};
            }
            pub fn write(k: *@This(), b: []const u8) void {
                k.w.writeAll(b) catch {};
            }
        };
        var k: Sink = .{ .w = w };
        quote.put(&k, x.s, x.style, .{ .utf8 = utf8 });
    }
};

/// gnulib quoteaf: always in shell quotes, as in "cannot open 'a b'".
pub fn qa(s: []const u8) Quoted {
    return .{ .s = s, .style = .shell_escape_always };
}
/// gnulib quotef: shell quotes only when needed, as in "a.txt: No such file".
pub fn qf(s: []const u8) Quoted {
    return .{ .s = s, .style = .shell_escape };
}
/// gnulib quote: for option values, as in "invalid mode: 'xyz'".
pub fn q(s: []const u8) Quoted {
    return .{ .s = s, .style = .locale };
}

// ── Memory ──────────────────────────────────────────────────────────────────

pub fn oom() noreturn {
    die(write_error_status, "memory exhausted", .{});
}

pub fn alloc(comptime T: type, n: usize) []T {
    return arena.alloc(T, n) catch oom();
}

pub fn dupe(s: []const u8) []const u8 {
    return arena.dupe(u8, s) catch oom();
}

pub fn dupeZ(s: []const u8) [:0]const u8 {
    const b = arena.allocSentinel(u8, s.len, 0) catch oom();
    @memcpy(b, s);
    return b;
}

/// "dir/name", without doubling the slash.
pub fn join(dir: []const u8, leaf: []const u8) []const u8 {
    const sep: []const u8 = if (dir.len > 0 and dir[dir.len - 1] == '/') "" else "/";
    return std.mem.concat(arena, u8, &.{ dir, sep, leaf }) catch oom();
}

test {
    _ = errno;
    _ = sys;
    _ = quote;
    _ = opts;
    _ = users;
    _ = time;
    _ = date;
    _ = proc;
    _ = mode;
    _ = size;
    _ = input;
    _ = remove;
    _ = copy;
    _ = moved;
    _ = attrs;
    _ = glob;
    _ = vercmp;
    _ = regex;
    _ = perl;
    _ = text;
    _ = scan;
    _ = fs;
    _ = digest;
    _ = procfs;
    _ = @import("out.zig");
    _ = @import("tests.zig");
}
