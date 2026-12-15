//! Application runner
//!
//! Main entry point for callback-style TUI applications: sets the terminal up, waits for
//! input or the tick, hands events to the event callback, and redraws through the
//! differential renderer.

const std = @import("std");
const core = @import("../core/core.zig");
const input = @import("../input/input.zig");
const render = @import("../render/render.zig");
const terminal = @import("terminal.zig");

pub const Buffer = core.Buffer;
pub const Size = core.Size;
pub const Rect = core.Rect;
pub const Event = input.Event;
pub const Parser = input.Parser;
pub const Renderer = render.Renderer;
pub const TerminalMode = render.TerminalMode;
pub const Terminal = terminal.Terminal;

/// Application configuration
pub const Config = struct {
    /// Enable mouse support
    mouse_enabled: bool = true,
    /// Enable focus tracking
    focus_tracking: bool = true,
    /// Use alternate screen buffer
    alt_screen: bool = true,
    /// Tick rate for animations (ms, 0 = disabled)
    tick_rate_ms: u32 = 16, // ~60fps
    /// Initial terminal size (if not detected)
    default_size: Size = .{ .width = 80, .height = 24 },
};

/// Application state
pub const Application = struct {
    allocator: std.mem.Allocator,
    config: Config,
    renderer: Renderer,
    buffer: Buffer,
    running: bool,
    size: Size,
    /// User-provided render callback
    render_fn: ?*const fn (*Buffer, Size) void,
    /// User-provided event handler
    event_fn: ?*const fn (Event) bool,
    /// User context pointer
    user_data: ?*anyopaque,

    const Self = @This();

    /// Create a new application
    pub fn init(allocator: std.mem.Allocator, config: Config) !Self {
        const size = detectTerminalSize() orelse config.default_size;
        return Self{
            .allocator = allocator,
            .config = config,
            .renderer = Renderer.init(allocator),
            .buffer = try Buffer.init(allocator, size.width, size.height),
            .running = false,
            .size = size,
            .render_fn = null,
            .event_fn = null,
            .user_data = null,
        };
    }

    /// Clean up resources
    pub fn deinit(self: *Self) void {
        self.buffer.deinit();
        self.renderer.deinit();
    }

    /// Set the render callback
    pub fn setRenderCallback(self: *Self, callback: *const fn (*Buffer, Size) void) void {
        self.render_fn = callback;
    }

    /// Set the event handler
    pub fn setEventCallback(self: *Self, callback: *const fn (Event) bool) void {
        self.event_fn = callback;
    }

    /// Set user data pointer
    pub fn setUserData(self: *Self, data: *anyopaque) void {
        self.user_data = data;
    }

    /// Start the application
    pub fn run(self: *Self) !void {
        var term = try Terminal.init(.{
            .alt_screen = self.config.alt_screen,
            .mouse = self.config.mouse_enabled,
            .focus = self.config.focus_tracking,
            .default_size = self.config.default_size,
        });
        defer term.deinit();

        try self.applySize(term.size);
        self.renderer.invalidate();
        self.running = true;

        while (self.running) {
            self.renderer.sync_output = term.sync_supported;
            try self.renderFrame();

            const tick: ?u32 = if (self.config.tick_rate_ms > 0) self.config.tick_rate_ms else null;
            var got_input = false;
            var ctx = Ctx{ .app = self, .got_input = &got_input };
            const r = try term.wait(tick, null, &ctx, Ctx.onEvent);
            if (r.eof or r.quit) self.running = false;
            if (!got_input and tick != null and self.running) {
                if (!self.handleEvent(.tick)) self.running = false;
            }
        }
    }

    const Ctx = struct {
        app: *Self,
        got_input: *bool,

        fn onEvent(ctx: *Ctx, ev: Event) void {
            const self = ctx.app;
            if (!self.running) return;
            switch (ev) {
                .resize => |r| {
                    self.applySize(.{ .width = r.width, .height = r.height }) catch {
                        self.running = false;
                        return;
                    };
                },
                else => ctx.got_input.* = true,
            }
            if (!self.handleEvent(ev)) self.running = false;
        }
    };

    fn applySize(self: *Self, size: Size) !void {
        if (size.width == self.size.width and size.height == self.size.height and
            self.buffer.width == size.width and self.buffer.height == size.height) return;
        self.size = size;
        try self.buffer.resize(size.width, size.height);
        try self.renderer.handleResize(size.width, size.height);
    }

    /// Stop the application
    pub fn quit(self: *Self) void {
        self.running = false;
    }

    /// Request a redraw
    pub fn redraw(self: *Self) void {
        self.renderer.invalidate();
    }

    /// Get current terminal size
    pub fn getSize(self: *const Self) Size {
        return self.size;
    }

    /// Get drawing area
    pub fn getArea(self: *const Self) Rect {
        return .{ .x = 0, .y = 0, .width = self.size.width, .height = self.size.height };
    }

    fn renderFrame(self: *Self) !void {
        self.buffer.clear();
        if (self.render_fn) |render_fn| {
            render_fn(&self.buffer, self.size);
        }
        try self.renderer.render(&self.buffer);
    }

    fn handleEvent(self: *Self, event: Event) bool {
        // Default Ctrl+C handling
        if (event.isCtrlC()) {
            return false;
        }
        if (self.event_fn) |event_fn| {
            return event_fn(event);
        }
        return true;
    }
};

/// The terminal's size from TIOCGWINSZ on stdout (then stdin), or null.
fn detectTerminalSize() ?Size {
    const platform = @import("../platform/platform.zig");
    const ws = platform.windowSize(platform.stdout_fd) orelse platform.windowSize(platform.stdin_fd) orelse return null;
    return .{ .width = ws.cols, .height = ws.rows };
}

test "Application init" {
    _ = Config{};
}
