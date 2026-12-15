//! The controlling terminal as an event source.
//!
//! One `wait` call polls the terminal's input, a wake pipe and an optional extra descriptor,
//! then delivers what happened as events:
//!
//! - Input is read only after `poll` reports it readable (never O_NONBLOCK), so this works
//!   where a read with nothing there blocks (Zigix).
//! - Anything else that must wake the loop writes a byte to the wake pipe: the SIGWINCH
//!   handler, and other threads (an agent runtime delivering events). A signal does not
//!   interrupt `poll` everywhere, so nothing depends on EINTR.
//! - A lone ESC is resolved by the parser's `timeout()` once `escape_timeout_ms` passes
//!   with no further input.
//! - The size is re-measured on SIGWINCH and on a timer (TIOCGWINSZ, or a cursor-position
//!   report where the ioctl is not available), so a resize is seen even without the signal.
//! - At start the terminal is asked whether it has synchronized output (DECRQM 2026).

const std = @import("std");
const platform = @import("../platform/platform.zig");
const input = @import("../input/input.zig");
const core = @import("../core/core.zig");

pub const Event = input.Event;
pub const Parser = input.Parser;
pub const Size = core.Size;
pub const Fd = platform.Fd;

pub const Options = struct {
    alt_screen: bool = true,
    mouse: bool = false,
    focus: bool = false,
    bracketed_paste: bool = true,
    /// Ask whether the terminal has synchronized output (mode 2026).
    query_sync: bool = true,
    escape_timeout_ms: u32 = input.parser.default_escape_timeout_ms,
    /// Re-measure interval when SIGWINCH is installed (a backstop) and when it is not.
    remeasure_with_signal_ms: u32 = 1000,
    remeasure_without_signal_ms: u32 = 250,
    default_size: Size = .{ .width = 80, .height = 24 },
};

pub const WaitResult = struct {
    /// The wake pipe had bytes (another thread or the resize handler asked for a pass).
    woken: bool = false,
    /// The extra descriptor is readable.
    extra_ready: bool = false,
    /// Terminal input ended (hang-up or end of file).
    eof: bool = false,
    /// SIGTERM or SIGHUP arrived: leave the loop and restore the terminal.
    quit: bool = false,
};

pub const Terminal = struct {
    opts: Options,
    in_fd: Fd = platform.stdin_fd,
    out_fd: Fd = platform.stdout_fd,
    raw: platform.RawMode,
    wake: [2]Fd,
    winch: bool,
    parser: Parser = .{},
    /// When the parser started holding bytes (ms), for the escape timeout.
    held_since: ?u64 = null,
    size: Size,
    last_measure: u64,
    /// TIOCGWINSZ failed: size comes from cursor-position reports.
    measure_by_cpr: bool = false,
    cpr_outstanding: bool = false,
    sync_supported: bool = false,

    pub fn init(opts: Options) !Terminal {
        const wake = try platform.pipe();
        var self = Terminal{
            .opts = opts,
            .raw = platform.RawMode.enter(platform.stdin_fd),
            .wake = wake,
            .winch = false,
            .size = opts.default_size,
            .last_measure = platform.monotonicMs(),
        };
        self.winch = platform.installWinch(wake[1]);
        if (platform.windowSize(self.out_fd) orelse platform.windowSize(self.in_fd)) |ws| {
            self.size = .{ .width = ws.cols, .height = ws.rows };
        } else {
            self.measure_by_cpr = true;
        }
        if (opts.alt_screen) self.send("\x1b[?1049h");
        if (opts.bracketed_paste) self.send("\x1b[?2004h");
        if (opts.mouse) self.send("\x1b[?1000h\x1b[?1002h\x1b[?1006h");
        if (opts.focus) self.send("\x1b[?1004h");
        if (opts.query_sync) self.send("\x1b[?2026$p");
        if (self.measure_by_cpr) self.requestCpr();
        return self;
    }

    /// Restore the terminal: modes off, cursor shown, attributes reset, raw mode left.
    pub fn deinit(self: *Terminal) void {
        if (self.opts.focus) self.send("\x1b[?1004l");
        if (self.opts.mouse) self.send("\x1b[?1006l\x1b[?1002l\x1b[?1000l");
        if (self.opts.bracketed_paste) self.send("\x1b[?2004l");
        self.send("\x1b[0m\x1b[?25h");
        if (self.opts.alt_screen) self.send("\x1b[?1049l");
        platform.uninstallWinch();
        self.raw.restore();
        platform.close(self.wake[0]);
        platform.close(self.wake[1]);
    }

    /// Descriptor other threads write one byte to, to wake `wait`.
    pub fn wakeFd(self: *const Terminal) Fd {
        return self.wake[1];
    }

    pub fn send(self: *Terminal, bytes: []const u8) void {
        platform.writeAll(self.out_fd, bytes) catch {};
    }

    fn requestCpr(self: *Terminal) void {
        // Save the cursor, go as far as the terminal allows, ask where that is, restore.
        self.send("\x1b7\x1b[999;999H\x1b[6n\x1b8");
        self.parser.expect_cpr = true;
        self.cpr_outstanding = true;
    }

    /// Wait for input, a wake-up, the extra descriptor, or `timeout_ms` (null: only as long
    /// as the escape and re-measure timers allow). Every event is passed to `onEvent`
    /// before `wait` returns; paste text is valid only during that call.
    pub fn wait(
        self: *Terminal,
        timeout_ms: ?u32,
        extra_fd: ?Fd,
        ctx: anytype,
        comptime onEvent: fn (@TypeOf(ctx), Event) void,
    ) !WaitResult {
        var result = WaitResult{};
        const now = platform.monotonicMs();

        var t: u64 = timeout_ms orelse std.math.maxInt(u32);
        if (self.held_since) |since| {
            const due = since + self.opts.escape_timeout_ms;
            t = @min(t, if (due > now) due - now else 0);
        }
        const interval: u64 = if (self.winch) self.opts.remeasure_with_signal_ms else self.opts.remeasure_without_signal_ms;
        const measure_due = self.last_measure + interval;
        t = @min(t, if (measure_due > now) measure_due - now else 0);

        var fds: [3]platform.PollFd = undefined;
        fds[0] = .{ .fd = self.in_fd, .events = platform.POLLIN, .revents = 0 };
        fds[1] = .{ .fd = self.wake[0], .events = platform.POLLIN, .revents = 0 };
        var n: usize = 2;
        if (extra_fd) |fd| {
            fds[2] = .{ .fd = fd, .events = platform.POLLIN, .revents = 0 };
            n = 3;
        }
        _ = try platform.poll(fds[0..n], @intCast(@min(t, std.math.maxInt(i32))));

        var remeasure = false;
        if (fds[0].revents & platform.POLLIN != 0) {
            var buf: [4096]u8 = undefined;
            const got = try platform.read(self.in_fd, &buf);
            if (got == 0) {
                result.eof = true;
            } else {
                for (buf[0..got]) |b| {
                    if (self.parser.feed(b)) |ev| self.dispatch(ev, ctx, onEvent, &remeasure);
                }
                self.held_since = if (self.parser.pending()) platform.monotonicMs() else null;
            }
        } else if (fds[0].revents & (platform.POLLHUP | platform.POLLERR | platform.POLLNVAL) != 0) {
            result.eof = true;
        }
        if (fds[1].revents & platform.POLLIN != 0) {
            var buf: [64]u8 = undefined;
            const got = platform.read(self.wake[0], &buf) catch 0;
            result.woken = true;
            if (std.mem.indexOfScalar(u8, buf[0..got], 'W') != null) remeasure = true;
            if (std.mem.indexOfScalar(u8, buf[0..got], 'Q') != null) result.quit = true;
        }
        if (n == 3 and fds[2].revents & (platform.POLLIN | platform.POLLHUP) != 0) result.extra_ready = true;

        const after = platform.monotonicMs();
        if (self.held_since) |since| {
            if (after >= since + self.opts.escape_timeout_ms) {
                self.held_since = null;
                if (self.parser.timeout()) |ev| self.dispatch(ev, ctx, onEvent, &remeasure);
            }
        }
        if (remeasure or after >= self.last_measure + interval) {
            self.last_measure = after;
            self.measure(ctx, onEvent);
        }
        return result;
    }

    fn dispatch(self: *Terminal, ev: Event, ctx: anytype, comptime onEvent: fn (@TypeOf(ctx), Event) void, remeasure: *bool) void {
        switch (ev) {
            .mode_report => |r| {
                if (r.mode == 2026) self.sync_supported = r.value == 1 or r.value == 2 or r.value == 3;
                return;
            },
            .cursor_report => |r| {
                if (self.cpr_outstanding) {
                    self.cpr_outstanding = false;
                    self.resizeTo(.{ .width = r.x + 1, .height = r.y + 1 }, ctx, onEvent);
                    return;
                }
            },
            else => {},
        }
        _ = remeasure;
        onEvent(ctx, ev);
    }

    fn measure(self: *Terminal, ctx: anytype, comptime onEvent: fn (@TypeOf(ctx), Event) void) void {
        if (!self.measure_by_cpr) {
            if (platform.windowSize(self.out_fd) orelse platform.windowSize(self.in_fd)) |ws| {
                self.resizeTo(.{ .width = ws.cols, .height = ws.rows }, ctx, onEvent);
                return;
            }
            self.measure_by_cpr = true;
        }
        if (!self.cpr_outstanding) self.requestCpr();
    }

    fn resizeTo(self: *Terminal, size: Size, ctx: anytype, comptime onEvent: fn (@TypeOf(ctx), Event) void) void {
        if (size.width == 0 or size.height == 0) return;
        if (size.width == self.size.width and size.height == self.size.height) return;
        self.size = size;
        onEvent(ctx, .{ .resize = .{ .width = size.width, .height = size.height } });
    }
};
