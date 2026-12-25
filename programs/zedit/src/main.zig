//! The `zedit` program: arguments, the terminal loop, and where recovery files go.

const std = @import("std");
const tui = @import("zig_tui");
const core = @import("core.zig");
const os = @import("os.zig");
const editor = @import("editor.zig");

/// A bug must not leave the terminal unusable: put it back, then report as usual. Text
/// recorded so far is in the recovery directory.
pub const panic = std.debug.FullPanic(struct {
    fn call(msg: []const u8, ra: ?usize) noreturn {
        os.writeAll(1, "\x1b[?2026l\x1b[?1004l\x1b[?1006l\x1b[?1002l\x1b[?1000l\x1b[?2004l\x1b[0m\x1b[?25h\x1b[?1049l");
        os.restoreTerminal();
        std.debug.defaultPanic(msg, ra);
    }
}.call);

const usage =
    \\usage: zedit [options] [+LINE[:COL]] [FILE...]
    \\
    \\  +LINE[:COL]    start the next file there
    \\  --tab N        columns between tab stops, 1 to 16 (8)
    \\  --no-mouse     leave the mouse to the terminal
    \\  --no-numbers   no line numbers
    \\  --version      print the version
    \\  --help         this
    \\
    \\Keys: F1 or Alt+H in the editor.
    \\
;

const version = "zedit 0.1.0\n";

fn print(fd: i32, s: []const u8) void {
    os.writeAll(fd, s);
}

fn exit(code: u8) noreturn {
    std.process.exit(code);
}

fn die(comptime fmt: []const u8, args: anytype) noreturn {
    var buf: [1024]u8 = undefined;
    print(2, std.fmt.bufPrint(&buf, "zedit: " ++ fmt ++ "\n", args) catch "zedit: error\n");
    exit(2);
}

const Loop = struct {
    e: *editor.Editor,
    failed: ?anyerror = null,

    fn onEvent(l: *Loop, ev: tui.Event) void {
        if (l.e.quit) return;
        l.e.handle(ev, os.monotonicMs()) catch |err| {
            // An action that ran out of memory did not happen; say so and go on.
            if (err == error.OutOfMemory or err == error.TooLarge) {
                l.e.say(true, "Out of memory: that was not done", .{});
            } else l.failed = err;
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const a = init.arena.allocator();
    var env: editor.Env = .{
        .fs = os.fs(),
        .state_dir = null,
        .cwd = undefined,
        .new_mode = os.newFileMode(),
        .seed = os.seed(),
    };
    const Item = struct { path: []const u8, at: ?[]const u8 };
    var items: std.ArrayListUnmanaged(Item) = .empty;
    var at: ?[]const u8 = null;
    var only_files = false;
    var args = init.minimal.args.iterate();
    _ = args.next();
    while (args.next()) |arg| {
        if (only_files or arg.len < 2 or (arg[0] != '-' and arg[0] != '+')) {
            try items.append(a, .{ .path = arg, .at = at });
            at = null;
        } else if (arg[0] == '+' and std.ascii.isDigit(arg[1])) {
            at = arg[1..];
        } else if (arg[0] == '+') {
            try items.append(a, .{ .path = arg, .at = at });
            at = null;
        } else if (std.mem.eql(u8, arg, "--")) {
            only_files = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            print(1, usage);
            return;
        } else if (std.mem.eql(u8, arg, "--version")) {
            print(1, version);
            return;
        } else if (std.mem.eql(u8, arg, "--no-mouse")) {
            env.mouse = false;
        } else if (std.mem.eql(u8, arg, "--no-numbers")) {
            env.line_numbers = false;
        } else if (std.mem.eql(u8, arg, "--tab")) {
            const n = std.fmt.parseInt(u8, args.next() orelse "", 10) catch 0;
            if (n < 1 or n > 16) die("--tab takes a number from 1 to 16", .{});
            env.tab_width = n;
        } else die("unknown option {s}; --help lists them", .{arg});
    }
    var cwd_buf: [core.fs.max_path]u8 = undefined;
    env.cwd = os.cwd(&cwd_buf) catch "/";
    env.state_dir = stateDir(a, init.environ_map) catch null;

    if (!os.isTerminal(0) or !os.isTerminal(1)) die("needs a terminal", .{});

    var e = editor.Editor.init(gpa, env);
    defer e.deinit();
    for (items.items) |i| {
        try e.openFile(i.path);
        if (i.at) |s| try e.goToArg(s);
    }
    if (items.items.len == 0) {
        try e.newText();
        if (env.state_dir) |d| {
            const suffix = ".journal";
            for (os.list(a, d, "untitled-", 32) catch &.{}) |name| {
                if (name.len < 32 or !std.mem.endsWith(u8, name, suffix)) continue;
                // One question at a time; the others are offered at the next start.
                if (try e.recoverUntitled(name[0..32].*)) break;
            }
        }
    }
    if (e.env.state_dir == null and e.message.items.len == 0) {
        e.say(true, "No place for recovery files: unsaved text is not protected against a crash", .{});
    }
    if (items.items.len > 1 and e.mode == .edit) e.active = 0;

    os.rememberTerminal();
    var term = try tui.app.Terminal.init(.{ .mouse = env.mouse, .focus = true });
    defer term.deinit();
    var renderer = tui.Renderer.init(gpa);
    defer renderer.deinit();
    var buffer = try tui.Buffer.init(gpa, term.size.width, term.size.height);
    defer buffer.deinit();
    var loop: Loop = .{ .e = &e };
    e.now = os.monotonicMs();
    e.last_disk_check = e.now;

    while (!e.quit) {
        if (buffer.width != term.size.width or buffer.height != term.size.height) {
            try buffer.resize(term.size.width, term.size.height);
        }
        if (e.redraw) {
            renderer.invalidate();
            e.redraw = false;
        }
        renderer.sync_output = term.sync_supported;
        renderer.setCursor(try e.draw(&buffer));
        const lost = if (renderer.render(&buffer)) false else |_| true;
        if (e.out.items.len > 0) {
            term.send(e.out.items);
            e.out.clearRetainingCapacity();
        }
        const r = term.wait(if (e.busy()) 0 else e.nextTick(), null, &loop, Loop.onEvent) catch null;
        if (loop.failed) |err| {
            e.recordAll();
            return err;
        }
        // The terminal went away or we were told to stop: nobody can answer questions. What
        // is unsaved goes to the recovery directory.
        if (lost or r == null or r.?.eof or r.?.quit) {
            e.recordAll();
            break;
        }
        if (e.quit) break;
        e.work() catch |err| switch (err) {
            error.OutOfMemory, error.TooLarge => e.say(true, "Out of memory", .{}),
        };
        if (e.tabs.items.len > 0) e.tick(os.monotonicMs());
    }
}

/// `$XDG_STATE_HOME/zedit` or `~/.local/state/zedit`, made if missing.
fn stateDir(a: std.mem.Allocator, map: *const std.process.Environ.Map) !?[]const u8 {
    const path = blk: {
        if (map.get("XDG_STATE_HOME")) |x| {
            if (x.len > 0 and x[0] == '/') break :blk try std.fmt.allocPrint(a, "{s}/zedit", .{x});
        }
        const home = map.get("HOME") orelse return null;
        if (home.len == 0 or home[0] != '/') return null;
        break :blk try std.fmt.allocPrint(a, "{s}/.local/state/zedit", .{std.mem.trimEnd(u8, home, "/")});
    };
    try os.mkdirAll(path);
    // What is in it was typed in private.
    const st = try os.fs().stat(path);
    if (st.kind != .dir or st.mode & 0o022 != 0) return null;
    return path;
}
