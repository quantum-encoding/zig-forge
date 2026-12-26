//! zclip - copy to the clipboard and paste from it.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const local = core.digest.local;
const x11 = core.digest.x11;
const wayland = core.digest.wayland;
const toUtf8 = @import("latin1.zig").toUtf8;

pub const std_options = core.std_options;

const help =
    \\Usage: zclip [OPTION]...
    \\Copy standard input to the clipboard, or print what the clipboard holds.
    \\
    \\  -i, --copy        copy standard input; this is the default
    \\  -o, --paste       print the clipboard
    \\  -c, --clear       leave the clipboard empty
    \\  -p, --primary     use the primary selection, which the middle button pastes
    \\  -n, --no-newline  leave out newlines at the end
    \\  -f, --foreground  when copying, stay until something else is copied
    \\  -v, --verbose     say what was copied, and to where
    \\      --board NAME  on macOS, the pasteboard: general, find, font or ruler
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
    \\It speaks to the Wayland compositor or the X11 server itself, by WAYLAND_DISPLAY
    \\and DISPLAY. These keep no copy of the data, so a process stays in the background
    \\until something else is copied. On macOS, which has no primary selection, it runs
    \\/usr/bin/pbcopy and /usr/bin/pbpaste.
    \\
    \\Exit status is 0 if all went well, 1 if the clipboard holds no text or cannot be
    \\reached.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zclip", help, run);
}

const O = enum { copy, paste, clear, primary, chomp, foreground, verbose, board, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .copy, .s = 'i', .l = "copy" },
    .{ .id = .paste, .s = 'o', .l = "paste" },
    .{ .id = .clear, .s = 'c', .l = "clear" },
    .{ .id = .primary, .s = 'p', .l = "primary" },
    .{ .id = .chomp, .s = 'n', .l = "no-newline" },
    .{ .id = .foreground, .s = 'f', .l = "foreground" },
    .{ .id = .verbose, .s = 'v', .l = "verbose" },
    .{ .id = .board, .l = "board", .arg = .required },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const Settings = struct { do: O = .copy, primary: bool = false, chomp: bool = false, foreground: bool = false, verbose: bool = false, board: []const u8 = "general" };

fn run(args: []const []const u8) u8 {
    var s: Settings = .{};
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .copy, .paste, .clear => s.do = o.id,
        .primary => s.primary = true,
        .chomp => s.chomp = true,
        .foreground => s.foreground = true,
        .verbose => s.verbose = true,
        .board => s.board = for ([_][]const u8{ "general", "find", "font", "ruler" }) |b| {
            if (std.mem.eql(u8, b, o.value.?)) break b;
        } else core.usageErr(1, "invalid argument {f} for {f}", .{ core.q(o.value.?), core.q("--board") }),
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len > 0) core.usageErr(1, "extra operand {f}", .{core.q(p.operands.items[0])});
    if (!sys.is_linux) return darwin(&s);
    if (s.do == .paste) return paste(&s);

    // Read first: what is there stays until all of the new is at hand.
    const data = if (s.do == .clear) "" else input(&s);
    if (s.do == .copy and data.len == 0) s.do = .clear;
    const has = s.do == .copy;
    if (wayland.Connection.open(s.primary)) |c| {
        var w = c;
        w.own(has) catch |e| return trouble(e);
        tell(&s, data.len, "Wayland");
        if (!has or !stay(&s, w.fd)) return 0;
        w.serve(data) catch |e| return if (s.foreground) trouble(e) else 1;
        return 0;
    } else |e| if (core.getenv("DISPLAY") == null) return trouble(e);
    var d = x11.Display.open() catch |e| return trouble(e);
    const time = d.own(s.primary, has) catch |e| return trouble(e);
    tell(&s, data.len, "X11");
    if (!has or !stay(&s, d.fd)) return 0;
    d.serve(data, time) catch |e| return if (s.foreground and e != error.Closed) trouble(e) else 0;
    return 0;
}

fn input(s: *const Settings) []const u8 {
    const all = core.input.readAll(0) catch |e| core.dieErr(1, e, "standard input", .{});
    return if (s.chomp) std.mem.trimEnd(u8, all, "\r\n") else all;
}

fn tell(s: *const Settings, n: usize, where: []const u8) void {
    if (!s.verbose) return;
    if (s.do == .clear) return core.warn("cleared the {s} of {s}", .{ if (s.primary) "primary selection" else "clipboard", where });
    core.warn("copied {d} bytes to the {s} of {s}", .{ n, if (s.primary) "primary selection" else "clipboard", where });
}

/// Go on in the background, where the data is handed out. False in the process that
/// was started, which is done.
fn stay(s: *const Settings, socket: sys.fd_t) bool {
    core.out.flush();
    // One who pastes may go away in the middle.
    sys.onSignal(13, .ignore) catch {};
    if (s.foreground) return true;
    const pid = sys.fork() catch |e| core.dieErr(1, e, "cannot stay in the background", .{});
    if (pid > 0) return false;
    local.detach();
    // Keep nothing of the caller's: neither a folder nor a pipe that others wait for.
    sys.chdir("/") catch {};
    if (sys.open("/dev/null", .{ .mode = .rw })) |n| {
        for (0..3) |i| if (i != socket) sys.dup2(n, @intCast(i)) catch {};
    } else |_| {}
    return true;
}

/// Where pasted text goes.
const Sink = struct {
    chomp: bool,
    count: u64 = 0,
    /// Newlines that are held back, as they may be the last.
    held: std.ArrayListUnmanaged(u8) = .empty,

    /// Bytes of an item, as X11 counts them.
    pub const unit = 1;
    pub fn failed(_: *const Sink) bool {
        return core.out.failed();
    }
    pub fn write(k: *Sink, b: []const u8, latin1: bool) void {
        k.count += b.len;
        if (!latin1) return k.put(b);
        var two: [2]u8 = undefined;
        for (b) |c| k.put(toUtf8(c, &two));
    }
    fn put(k: *Sink, b: []const u8) void {
        if (!k.chomp) return core.out.write(b);
        const end = std.mem.trimEnd(u8, b, "\r\n").len;
        if (end > 0) {
            core.out.write(k.held.items);
            k.held.clearRetainingCapacity();
            core.out.write(b[0..end]);
        }
        k.held.appendSlice(core.arena, b[end..]) catch core.oom();
    }
};

fn paste(s: *const Settings) u8 {
    var sink: Sink = .{ .chomp = s.chomp };
    if (wayland.Connection.open(s.primary)) |c| {
        var w = c;
        w.paste(&sink) catch |e| return trouble(e);
        return 0;
    } else |e| if (core.getenv("DISPLAY") == null) return trouble(e);
    var d = x11.Display.open() catch |e| return trouble(e);
    d.paste(s.primary, &sink) catch |e| return trouble(e);
    return 0;
}

fn trouble(e: (x11.Error || wayland.Error)) u8 {
    switch (e) {
        error.NoDisplay => core.warn("no display: neither WAYLAND_DISPLAY nor DISPLAY leads to one", .{}),
        error.NoManager => core.warn("this Wayland compositor keeps the clipboard from programs without a window, and there is no X11", .{}),
        error.Refused => core.warn("the display server refuses", .{}),
        error.Protocol => core.warn("the display server sent something unexpected", .{}),
        error.Closed => core.warn("the display server closed the connection", .{}),
        error.Timeout => core.warn("no answer; the program that copied may hang", .{}),
        error.Empty => core.warn("the clipboard holds no text", .{}),
        else => |x| core.fail(x, "cannot reach the display server", .{}),
    }
    return 1;
}

/// Hand over to Apple's own tools, which are named by their full path.
fn darwin(s: *Settings) u8 {
    const pasting = s.do == .paste;
    const path: []const u8 = if (pasting) "/usr/bin/pbpaste" else "/usr/bin/pbcopy";
    const data = if (s.do == .copy) input(s) else "";
    const argv = core.arena.allocSentinel(?[*:0]const u8, 3, null) catch core.oom();
    argv[0] = core.dupeZ(path);
    argv[1] = "-pboard";
    argv[2] = core.dupeZ(s.board);
    // They take the text for UTF-8 only if the locale says so.
    var env: std.ArrayListUnmanaged(?[*:0]const u8) = .empty;
    for (core.environ) |e| {
        const v = std.mem.span(e orelse continue);
        if (std.mem.startsWith(u8, v, "LC_") or std.mem.startsWith(u8, v, "LANG=")) continue;
        env.append(core.arena, e) catch core.oom();
    }
    env.append(core.arena, "LC_ALL=en_US.UTF-8") catch core.oom();
    const envp = env.toOwnedSliceSentinel(core.arena, null) catch core.oom();
    sys.onSignal(13, .ignore) catch {};
    const p = sys.pipe() catch |e| core.dieErr(1, e, "pipe", .{});
    // It reads from the pipe to copy, and writes to it to paste.
    const mine: usize = if (pasting) 0 else 1;
    const pid = sys.fork() catch |e| core.dieErr(1, e, "fork", .{});
    if (pid == 0) {
        sys.onSignal(13, .default) catch {};
        sys.dup2(p[1 - mine], @intCast(1 - mine)) catch sys.exit(126);
        sys.execve(path, argv.ptr, envp.ptr) catch {};
        sys.exit(127);
    }
    sys.close(p[1 - mine]);
    if (pasting) {
        var sink: Sink = .{ .chomp = s.chomp };
        var b: [65536]u8 = undefined;
        while (!sink.failed()) {
            const n = sys.read(p[0], &b) catch break;
            if (n == 0) break;
            sink.write(b[0..n], false);
        }
    } else sys.writeAll(p[1], data) catch {};
    sys.close(p[mine]);
    const w = sys.wait(pid, .{}, false) catch |e| core.dieErr(1, e, "{s}", .{path});
    if (w.?.exit != .exited or w.?.exit.exited != 0) core.die(1, "{s} failed", .{path});
    if (!pasting) tell(s, data.len, "macOS");
    return 0;
}
