//! The client side of zwp for a zui program: one window, two shared buffers, the configure and
//! frame rules, and input turned into zui events. System calls are behind `zwp.Transport` and
//! `Shm`, so the same code runs in the tests and on zigix. A separate module: a program that
//! uses it links none of the compositor.

const std = @import("std");
const zwp = @import("zwp");
const zr = @import("zraster");
const zui = @import("zui");
const p = zwp.protocol;

/// A memfd sealed against shrinking, mapped writable. The descriptor goes to zcomp.
pub const Memory = struct { fd: zwp.Fd, bytes: []align(4096) u8 };

pub const Shm = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        create: *const fn (*anyopaque, len: usize) error{OutOfMemory}!Memory,
        /// Close the descriptor; the mapping stays.
        closeFd: *const fn (*anyopaque, zwp.Fd) void,
        unmap: *const fn (*anyopaque, []align(4096) u8) void,
        /// Map memory that came with a message, writable. Null if it is not `len` bytes or can still shrink.
        /// The descriptor stays open. Without this function the program does not say what it shows.
        open: ?*const fn (*anyopaque, zwp.Fd, len: usize) ?[]align(4096) u8 = null,
    };
};

pub const Error = zwp.ProtocolError || zwp.transport.SendRequestError || error{
    /// zcomp ended the connection; `App.refused` has its reason, if it gave one.
    Disconnected,
    InvalidSize,
};

pub const Options = struct {
    title: []const u8,
    name: []const u8,
    /// Logical pixels.
    width: u32,
    height: u32,
    min_width: u32 = 0,
    min_height: u32 = 0,
    /// Called when the window gains or loses the keyboard.
    on_focus: ?*const fn (*anyopaque, bool) void = null,
    /// Sees each press before the widgets do; true keeps it from them.
    on_key: ?*const fn (*anyopaque, zui.event.Key) bool = null,
    /// The user asked for the window to close. Without this, `App.closing` is set.
    on_close: ?*const fn (*anyopaque) void = null,
    /// What became of that, asked after each `turn` until it is settled. A program that asks the user before it
    /// closes needs it: a session ends only when its windows are closed or the user has answered each.
    close_state: ?*const fn (*anyopaque) CloseState = null,
    /// The window is the panel's: along the bottom edge, `height` logical pixels high, which
    /// other windows are kept off. Only on the panel's connection; `width` and the rest of the
    /// sizes are not used.
    panel: bool = false,
    /// A window of another program is new or changed, or (null) is gone. The title is the
    /// callee's to copy.
    on_window: ?*const fn (*anyopaque, window: u32, p.PanelFlags, title: ?[]const u8) void = null,
    /// What the program of a window calls itself; before `on_window` first tells of that window.
    on_program: ?*const fn (*anyopaque, window: u32, name: []const u8) void = null,
    /// How `closeAll` goes on.
    on_closing: ?*const fn (*anyopaque, window: u32, p.ClosingState) void = null,
    /// The key for the panel's menu.
    on_menu: ?*const fn (*anyopaque) void = null,
    /// The user pastes elsewhere what `offerText` offered: write it to this pipe, without waiting,
    /// and close it. The descriptor is the callee's.
    on_copy: ?*const fn (*anyopaque, zwp.Fd) void = null,
    /// Of the panel's window, the part that has something in it, in logical pixels; the rest of it is see-through, and
    /// while no menu is open a click there is for the windows below. Null: all of it. Asked before each frame.
    shape: ?*const fn (*anyopaque) ?zr.Rect = null,
    /// The window has the size zcomp gave it.
    on_size: ?*const fn (*anyopaque) void = null,
    ctx: *anyopaque = undefined,
};

pub const CloseState = enum {
    /// It closes, or is about to.
    going,
    /// The user has a question to answer.
    asking,
    /// The user wants it to stay.
    kept,
};

pub const text_mime = "text/plain;charset=utf-8";

const Buffer = struct {
    id: u32 = 0,
    bytes: []align(4096) u8 = &.{},
    surface: zr.Surface = undefined,
    free: bool = true,
    /// Where it differs from the picture in `App.shadow`.
    stale: zr.Region = .{},
};

/// All that a window of one size is drawn with.
const Memories = struct { buffers: [2]Buffer = .{ .{}, .{} }, shadow: ?zr.Surface = null };

const window_id = 1;

pub const App = struct {
    allocator: std.mem.Allocator,
    conn: zwp.Transport,
    shm: Shm,
    session: zwp.ClientSession,
    opts: Options,
    ui: *zui.Ui,
    scale: u32 = 1,
    serial: u32 = 0,
    next_id: u32 = window_id + 1,
    buffers: [2]Buffer = .{ .{}, .{} },
    /// The window's picture; the damage of each frame is copied into the buffer sent.
    shadow: ?zr.Surface = null,
    /// The panel's memory of the size it had before, for the next time it has it: new memory costs a
    /// fault for each page.
    spare: Memories = .{},
    configured: ?p.Configure = null,
    frame_pending: bool = false,
    /// Memory to describe the window in, once all that changed is drawn: before that it would
    /// tell more than the display shows, and places of another size.
    asked: [4]?zwp.Fd = @splat(null),
    px: f32 = 0,
    py: f32 = 0,
    /// Frames zcomp has shown, and those it was given.
    shown: u64 = 0,
    drawn: u64 = 0,
    /// The menu or dialog on top in the last frame drawn, and the first frame that had it there.
    top: ?zui.Widget = null,
    top_since: u64 = 0,
    refused: ?u32 = null,
    /// Of the last key or button: what asks for something names it.
    input_serial: u32 = 0,
    mods: zui.event.Mods = .{},
    /// The panel's window is higher than the bar: `room` logical pixels, or the whole output for 0.
    expanded: bool = false,
    room: u32 = 0,
    /// The most it had, but for the whole output.
    most: u32 = 0,
    /// What zcomp was told of `Options.shape`.
    shape: p.PanelShape = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    /// A height was asked for, and zcomp has not answered.
    sizing: bool = false,
    /// The `close` that is not settled, by its serial; 0: none. And whether it was said that the user is asked.
    close_serial: u32 = 0,
    close_asking: bool = false,
    /// The program should end: the user closed the window and nobody objected.
    closing: bool = false,

    /// `ui` is initialised already, at scale 1; the scale zcomp gives replaces it.
    pub fn init(allocator: std.mem.Allocator, conn: zwp.Transport, shm: Shm, ui: *zui.Ui, opts: Options) !App {
        var a = App{
            .allocator = allocator,
            .conn = conn,
            .shm = shm,
            .session = try zwp.ClientSession.init(allocator, .{ .max_windows = 1, .max_buffers = 8 }),
            .opts = opts,
            .ui = ui,
        };
        errdefer a.session.deinit(allocator);
        try a.request(0, .{ .hello = .{ .protocol_version = p.version_max, .client_name = opts.name } }, &.{});
        return a;
    }

    pub fn deinit(a: *App) void {
        for (a.asked) |f| if (f) |fd| a.shm.vtable.closeFd(a.shm.ptr, fd);
        for (a.buffers ++ a.spare.buffers) |b| if (b.bytes.len > 0) a.shm.vtable.unmap(a.shm.ptr, b.bytes);
        if (a.shadow) |*s| s.deinit(a.allocator);
        if (a.spare.shadow) |*s| s.deinit(a.allocator);
        a.session.deinit(a.allocator);
    }

    fn request(a: *App, object: u32, req: p.Request, fds: []const zwp.Fd) Error!void {
        var buf: [zwp.wire.max_message_size]u8 = undefined;
        a.serial +%= 1;
        try a.session.sent(object, req);
        zwp.transport.sendRequest(a.conn, &buf, object, a.serial, req, fds) catch |e| return if (e == error.Closed) error.Disconnected else e;
    }

    pub fn setTitle(a: *App, title: []const u8) Error!void {
        try a.request(window_id, .{ .set_title = .{ .title = title } }, &.{});
    }

    fn dock(a: *App) Error!void {
        const reserve = a.opts.height * a.scale;
        try a.request(window_id, .{ .panel_dock = .{ .reserve = reserve, .height = if (a.expanded) a.room * a.scale else reserve } }, &.{});
        a.sizing = true;
    }

    /// Give the panel's window room for a menu, `room` logical pixels or the whole output for 0.
    /// `on_size` tells when it is there. What the ui does not paint shows the windows below.
    pub fn expand(a: *App, room: u32) Error!void {
        if (a.expanded and a.room == room) return;
        a.expanded = true;
        a.room = room;
        a.most = @max(a.most, room);
        try a.dock();
    }

    /// The panel's window is as high as the bar again.
    pub fn collapse(a: *App) Error!void {
        if (!a.expanded) return;
        a.expanded = false;
        try a.dock();
    }

    /// Another bar, of this height.
    pub fn setBar(a: *App, height: u32) Error!void {
        a.opts.height = height;
        try a.dock();
    }

    fn tellClose(a: *App) Error!void {
        const ask = a.opts.close_state orelse return;
        if (a.close_serial == 0) return;
        const state = ask(a.opts.ctx);
        if (state == .going or (state == .asking and a.close_asking)) return;
        const serial = a.close_serial;
        if (state == .kept) a.close_serial = 0 else a.close_asking = true;
        if (a.session.version < p.requestSince(.close_state)) return;
        try a.request(window_id, .{ .close_state = .{ .serial = serial, .state = if (state == .kept) .kept else .asking } }, &.{});
    }

    /// The panel's user wants to leave: every window is asked to close, and `on_closing` tells how that goes. Again
    /// while it goes on: the window that is waited for comes forward. False: zcomp does not know how.
    pub fn closeAll(a: *App) Error!bool {
        if (a.session.version < p.requestSince(.panel_close_all)) return false;
        try a.request(0, .{ .panel_close_all = .{ .serial = a.input_serial } }, &.{});
        return true;
    }

    /// Ask no further window.
    pub fn keepAll(a: *App) Error!void {
        if (a.session.version >= p.requestSince(.panel_keep)) try a.request(0, .panel_keep, &.{});
    }

    /// End the program of the window that `on_closing` just called silent.
    pub fn endWindow(a: *App, window: u32) Error!void {
        try a.request(0, .{ .panel_end_window = .{ .window = window, .serial = a.input_serial } }, &.{});
    }

    fn tellShape(a: *App) Error!void {
        const ask = a.opts.shape orelse return;
        if (a.session.version < p.requestSince(.panel_shape)) return;
        const s: p.PanelShape = if (ask(a.opts.ctx)) |r|
            .{ .x = @as(u32, @intCast(@max(0, r.x))) * a.scale, .y = @as(u32, @intCast(@max(0, r.y))) * a.scale, .width = @as(u32, @intCast(@max(0, r.w))) * a.scale, .height = @as(u32, @intCast(@max(0, r.h))) * a.scale }
        else
            .{ .x = 0, .y = 0, .width = 0, .height = 0 };
        if (std.meta.eql(s, a.shape)) return;
        a.shape = s;
        try a.request(window_id, .{ .panel_shape = s }, &.{});
    }

    /// Bring forward a window `on_window` told of.
    pub fn activate(a: *App, window: u32) Error!void {
        try a.request(0, .{ .panel_activate = .{ .window = window, .serial = a.input_serial } }, &.{});
    }

    /// This program started the child `pid`, for the last key or button it got: the child's first
    /// window may take the keyboard. To be said before the child connects.
    pub fn launched(a: *App, pid: u32) Error!void {
        if (!a.opts.panel) {
            if (a.session.version < p.requestSince(.launch)) return;
            return a.request(0, .{ .launch = .{ .pid = pid, .serial = a.input_serial } }, &.{});
        }
        if (a.session.version < p.requestSince(.panel_launch)) return;
        try a.request(0, .{ .panel_launch = .{ .pid = pid, .serial = a.input_serial } }, &.{});
    }

    /// The user copied text here, with the last key or button.
    pub fn offerText(a: *App) Error!void {
        try a.request(0, .{ .clipboard_offer = .{ .serial = a.input_serial, .mime_types = &.{text_mime} } }, &.{});
    }

    /// The user pastes here: what was copied comes through the pipe whose writing end `fd` is,
    /// and then its end; only the end, if there is nothing or the last key was not one that
    /// pastes. The caller closes its own copy of `fd` afterwards.
    pub fn requestText(a: *App, fd: zwp.Fd) Error!void {
        try a.request(0, .{ .clipboard_request = .{ .serial = a.input_serial, .mime = text_mime } }, &.{fd});
    }

    /// Handle every message waiting, then draw if there is something to draw and zcomp is
    /// ready for it. Call when the connection is readable, and after changing the ui.
    pub fn turn(a: *App) Error!void {
        while (true) {
            var buf: [zwp.wire.max_message_size]u8 = undefined;
            // A key's text may be part of a password.
            defer std.crypto.secureZero(u8, &buf);
            var fds: [zwp.transport.max_fds_per_datagram]zwp.Fd = undefined;
            const r = a.conn.recv(&buf, &fds) catch |e| switch (e) {
                error.WouldBlock => break,
                error.Closed => return error.Disconnected,
            };
            var ours: usize = r.fd_count;
            defer for (fds[0..ours]) |fd| a.shm.vtable.closeFd(a.shm.ptr, fd);
            var scratch: zwp.Scratch = .{};
            const m = try a.session.receive(buf[0..r.len], r.fd_count, &scratch);
            if (m.body == .clipboard_send) if (a.opts.on_copy) |f| {
                ours = 0;
                f(a.opts.ctx, fds[0]);
            };
            if (m.body == .describe and !m.stale) for (&a.asked) |*f| if (f.* == null) {
                ours = 0;
                f.* = fds[0];
                break;
            };
            if (!m.stale) try a.event(m.header.object_id, m.body);
        }
        try a.tellClose();
        try a.draw();
        if (a.shadow == null or a.configured != null or !a.ui.dirty.isEmpty()) return;
        for (&a.asked) |*f| if (f.*) |fd| {
            f.* = null;
            a.describe(fd);
        };
    }

    fn describe(a: *App, fd: zwp.Fd) void {
        defer a.shm.vtable.closeFd(a.shm.ptr, fd);
        const open = a.shm.vtable.open orelse return;
        const bytes = open(a.shm.ptr, fd, zui.elements.size) orelse return;
        defer a.shm.vtable.unmap(a.shm.ptr, bytes);
        zui.describe.window(a.ui, bytes[0..zui.elements.size]);
    }

    fn event(a: *App, object: u32, ev: p.Event) Error!void {
        const ui = a.ui;
        switch (ev) {
            .welcome => |m| {
                a.scale = @max(1, @min(m.scale, 8));
                ui.scale = @intCast(a.scale);
                ui.theme.scale = ui.scale;
                try a.request(0, .{ .window_create = .{ .new_id = window_id } }, &.{});
                try a.request(window_id, .{ .set_title = .{ .title = a.opts.title } }, &.{});
                if (a.opts.panel) {
                    ui.background = 0;
                    return a.dock();
                }
                try a.request(window_id, .{ .set_min_size = .{ .width = a.opts.min_width * a.scale, .height = a.opts.min_height * a.scale } }, &.{});
            },
            // Acknowledged when drawn: only the newest matters.
            .configure => |m| a.configured = m,
            .frame_done => {
                a.frame_pending = false;
                a.shown += 1;
            },
            .buffer_release => for ([_]*Buffer{ &a.buffers[0], &a.buffers[1], &a.spare.buffers[0], &a.spare.buffers[1] }) |b| {
                if (b.id == object) b.free = true;
            },
            .focus_in, .focus_out => {
                // What is let go elsewhere is not told here.
                a.mods = .{};
                if (a.opts.on_focus) |f| f(a.opts.ctx, ev == .focus_in);
            },
            .key => |m| {
                a.mods = .{ .shift = m.modifiers.shift, .ctrl = m.modifiers.ctrl, .alt = m.modifiers.alt, .super = m.modifiers.super, .caps = m.modifiers.caps_lock };
                if (m.state == .released) return;
                a.input_serial = m.serial;
                const k: zui.event.Key = .{
                    .sym = m.keysym,
                    .mods = a.mods,
                    .text = m.utf8,
                };
                if (a.opts.on_key) |f| if (f(a.opts.ctx, k)) return;
                ui.dispatch(.{ .key = k });
            },
            .pointer_enter => |m| a.motion(m.x, m.y),
            .pointer_motion => |m| a.motion(m.x, m.y),
            .pointer_leave => ui.dispatch(.leave),
            .pointer_button => |m| {
                a.input_serial = m.serial;
                // zcomp sent this before it said the frame was shown: it was meant for what was there before.
                if (m.state == .pressed and a.unseen()) return;
                ui.dispatch(.{ .button = .{ .x = a.px, .y = a.py, .button = @truncate(m.button), .pressed = m.state == .pressed, .mods = a.mods } });
            },
            .panel_window => |m| if (a.opts.on_window) |f| f(a.opts.ctx, m.window, m.flags, m.title),
            // One that is not known here, or for which there is no memory, leaves things as they are.
            .theme => |m| if (zui.theme.named(m.name)) |t| {
                if (zui.Theme.of(a.allocator, t)) |theme| ui.setTheme(theme) else |_| {}
            },
            .panel_program => |m| if (a.opts.on_program) |f| f(a.opts.ctx, m.window, m.name),
            .panel_closing => |m| if (a.opts.on_closing) |f| f(a.opts.ctx, m.window, m.state),
            .panel_window_gone => |m| if (a.opts.on_window) |f| f(a.opts.ctx, m.window, .{}, null),
            .panel_menu => |m| {
                a.input_serial = m.serial;
                if (a.unseen()) return;
                if (a.opts.on_menu) |f| f(a.opts.ctx);
            },
            .pointer_axis => |m| if (m.axis == .vertical) {
                // zcomp sends 15 logical pixels a wheel click; zui scrolls in clicks.
                const px = @as(f32, @floatFromInt(m.value)) / 256;
                ui.dispatch(.{ .scroll = .{ .x = a.px, .y = a.py, .dy = px / @as(f32, @floatFromInt(15 * a.scale)) } });
            },
            .protocol_error => |m| {
                a.refused = m.code;
                return error.Disconnected;
            },
            .close => |m| {
                // The answer says the message arrived, whatever the program then decides.
                try a.request(window_id, .{ .ack_close = .{ .serial = m.serial } }, &.{});
                a.close_serial = m.serial;
                a.close_asking = false;
                if (a.opts.on_close) |f| f(a.opts.ctx) else a.closing = true;
            },
            .clipboard_send, .selection, .describe => {},
        }
    }

    fn motion(a: *App, x: i32, y: i32) void {
        const d = 256 * @as(f32, @floatFromInt(a.scale));
        a.px = @as(f32, @floatFromInt(x)) / d;
        a.py = @as(f32, @floatFromInt(y)) / d;
        a.ui.dispatch(.{ .motion = .{ .x = a.px, .y = a.py } });
    }

    /// Whether a menu or dialog is open that has not been on the display yet.
    fn unseen(a: *const App) bool {
        const top = a.ui.top() orelse return false;
        const last = a.top orelse return true;
        return !last.eql(top) or a.shown < a.top_since;
    }

    fn draw(a: *App) Error!void {
        if (a.frame_pending) return;
        if (a.configured) |c| {
            const w = if (c.width == 0) a.opts.width * a.scale else c.width;
            const h = if (c.height == 0) a.opts.height * a.scale else c.height;
            const same = if (a.shadow) |s| s.width == w and s.height == h else false;
            if (!same) try a.resize(w, h);
            a.sizing = false;
            // Before it is drawn: what is opened now is in the first frame of this size.
            if (a.opts.on_size) |f| f(a.opts.ctx);
        }
        const shadow = a.shadow orelse return;
        const b = for (&a.buffers) |*b| {
            if (b.free) break b;
        } else return;
        if (a.configured == null and a.ui.dirty.isEmpty()) return;
        const changed = a.ui.paint(shadow);
        for (&a.buffers) |*o| o.stale.addRegion(&changed);
        for (b.stale.slice()) |r| zr.ops.blit(.simd, b.surface, r.x, r.y, shadow, r, b.surface.bounds(), .src);
        b.stale.clear();

        if (a.configured) |c| try a.request(window_id, .{ .ack_configure = .{ .serial = c.serial } }, &.{});
        a.configured = null;
        try a.request(window_id, .{ .attach = .{ .buffer = b.id } }, &.{});
        var rects: [zr.Region.capacity]p.Rect = undefined;
        for (changed.slice(), 0..) |r, i| rects[i] = .{ .x = r.x, .y = r.y, .width = r.w, .height = r.h };
        try a.request(window_id, .{ .damage = .{ .rects = rects[0..changed.len] } }, &.{});
        try a.tellShape();
        try a.request(window_id, .commit, &.{});
        b.free = false;
        a.frame_pending = true;
        a.drawn += 1;
        const top = a.ui.top();
        const same = if (top) |t| if (a.top) |o| o.eql(t) else false else a.top == null;
        if (!same) a.top_since = a.drawn;
        a.top = top;
    }

    /// New buffers at `w`×`h` device pixels. zcomp keeps showing its own mapping of the old
    /// one until the next commit.
    fn resize(a: *App, w: u32, h: u32) Error!void {
        defer a.ui.resize((w + a.scale - 1) / a.scale, (h + a.scale - 1) / a.scale);
        var old: Memories = .{ .buffers = a.buffers, .shadow = a.shadow };
        a.buffers = .{ .{}, .{} };
        a.shadow = null;
        const again = if (a.spare.shadow) |s| s.width == w and s.height == h else false;
        if (again) {
            a.buffers = a.spare.buffers;
            a.shadow = a.spare.shadow;
            a.spare = .{};
        }
        // The bar's and its menu's, not a question's, which is as large as the output.
        const keep = a.opts.panel and if (old.shadow) |s| s.height <= @max(a.most, a.opts.height) * a.scale else false;
        if (keep) std.mem.swap(Memories, &old, &a.spare);
        try a.drop(&old);
        if (again) return;
        const len = @as(usize, w) * h * 4;
        for (&a.buffers) |*b| {
            const m = try a.shm.vtable.create(a.shm.ptr, len);
            defer a.shm.vtable.closeFd(a.shm.ptr, m.fd);
            const px: []zr.Pixel = @ptrCast(m.bytes[0..len]);
            b.* = .{ .id = a.next_id, .bytes = m.bytes, .surface = try zr.Surface.fromSlice(px, w, h, w) };
            a.next_id += 1;
            b.stale.add(b.surface.bounds());
            const req: p.Request = .{ .buffer_create = .{ .new_id = b.id, .format = if (a.opts.panel) .argb8888 else .xrgb8888, .offset = 0, .width = w, .height = h, .stride = w * 4 } };
            try a.request(0, req, &.{m.fd});
        }
        a.shadow = try zr.Surface.init(a.allocator, w, h);
    }

    fn drop(a: *App, m: *Memories) Error!void {
        for (m.buffers) |b| if (b.id != 0) a.shm.vtable.unmap(a.shm.ptr, b.bytes);
        if (m.shadow) |*s| s.deinit(a.allocator);
        for (m.buffers) |b| if (b.id != 0) try a.request(b.id, .buffer_destroy, &.{});
    }
};
