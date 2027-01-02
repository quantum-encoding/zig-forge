//! The compositor (GUI_SPEC §3.2, §3.3): clients, windows, z-order, focus, input routing, the
//! clipboard, damage and frames. It makes no system calls: buffers come through `Platform`,
//! messages through each client's `zwp.Transport`, frames through `Backend`, and the time is
//! an argument.
//!
//! The process calls `clientReadable`, `clientWritable`, `input`, `flipDone` and
//! `outputResized` as things happen, then `tick` once per wake-up, then closes the connections
//! `popClosed` names. `deadline` says when `tick` is next needed with nothing else happening:
//! null while idle, so an idle desktop sleeps.
//!
//! A client that breaks a rule is only marked (`fail`); `sweep` tears it down at the end of the
//! call, so no window or buffer disappears while something is walking them.

const std = @import("std");
const zwp = @import("zwp");
const zr = @import("zraster");
const zui = @import("zui");
const p = zwp.protocol;
const ErrorCode = zwp.errors.ErrorCode;
const platform_mod = @import("platform.zig");
const Platform = platform_mod.Platform;
const backend_mod = @import("backend.zig");
const Backend = backend_mod.Backend;
const input_mod = @import("input.zig");
const keymap = @import("keymap.zig");
const access = @import("access.zig");
const arrange = @import("arrange.zig");
const chrome_mod = @import("chrome.zig");
const mark_mod = @import("mark/root.zig");
const Chrome = chrome_mod.Chrome;
const Rect = zr.Rect;
const Region = zr.Region;
const ms = std.time.ns_per_ms;

pub const Limits = struct {
    objects: zwp.Limits = .{},
    max_clients: usize = 64,
    /// Bytes one client's buffers may map, whole pages.
    mapped_bytes: u64 = 256 << 20,
    /// Messages a second one client may send, and how many at once.
    message_rate: u32 = 4000,
    message_burst: u32 = 8000,
    /// Messages waiting for a client that does not read.
    out_queue: usize = 512,
};

pub const Options = struct {
    session_uid: u32,
    theme: chrome_mod.Theme,
    /// What the clients are told it is called; empty: nothing. It stays where it is.
    theme_name: []const u8 = "",
    limits: Limits = .{},
    /// No more than one frame per this long.
    frame_interval_ns: u64 = std.time.ns_per_s / 60,
    /// How long after an input event its serial still justifies a clipboard or raise request.
    serial_lifetime_ns: u64 = 5 * std.time.ns_per_s,
    /// How long a program the panel started has to show the window that may take the keyboard.
    launch_ns: u64 = 10 * std.time.ns_per_s,
    repeat_delay_ns: u64 = 500 * ms,
    repeat_interval_ns: u64 = 40 * ms,
    /// How long a client may take to answer `close` before it counts as not responding.
    close_answer_ns: u64 = 5 * std.time.ns_per_s,
    /// As all windows are asked to close: how long one may take after it answered before it says what it waits for,
    /// and how long the user may leave its question before the others are left alone.
    close_busy_ns: u64 = 15 * std.time.ns_per_s,
    close_asking_ns: u64 = 300 * std.time.ns_per_s,
    /// A client that cannot say that it asks is taken to do so after this.
    close_old_ns: u64 = std.time.ns_per_s,
    /// Holding the close button this long warns, then this long ends the client.
    hold_warn_ns: u64 = std.time.ns_per_s,
    hold_end_ns: u64 = 3 * std.time.ns_per_s,
    /// The panel hears of new windows and titles at most this often, `list_batch` at a time,
    /// whatever the windows' clients do.
    list_interval_ns: u64 = 50 * ms,
    /// For the login screen: one client with one window, centred, with no title bar, so there
    /// is nothing to move, resize or close, and nothing can be put over it.
    kiosk: bool = false,
    /// And its first frame waits for that window, for this long at the most: before it there would only be the
    /// background, and what is on the display until then is better to look at.
    first_window_ns: u64 = 20 * std.time.ns_per_s,
    /// Null: "us".
    layout: ?*const keymap.Layout = null,
    mark: Show = .none,
    /// For who wants no movement: of the mark only its light changes.
    less_motion: bool = false,
    /// How large the login screen draws, which a session's user may have otherwise. 0: as the theme.
    login_scale: u8 = 0,

    /// The moving Z (`mark`): nowhere, as the login screen has it, or the end of it over a session's first frames.
    pub const Show = union(enum) { none, login, welcome: mark_mod.Welcome };
};

/// A flip the device never reports is given up on after this long.
const flip_timeout_ns: u64 = std.time.ns_per_s;
/// Messages handled for one client per wake-up, so one client cannot hold up the rest.
const messages_per_turn = 64;
const double_click_ns = 400 * ms;
const list_batch = 32;

const Buffer = struct {
    client: *Client,
    id: u32,
    map: platform_mod.Mapping,
    surface: zr.Surface,
    /// XR24: the fourth byte is not alpha.
    is_opaque: bool,
    /// Holders: the client's object, and every window whose current or pending buffer it is.
    refs: u32 = 1,
    uses: u32 = 0,
    /// Still the client's object.
    named: bool = true,
};

const ConfigureState = struct {
    serial: u32,
    /// 0×0 leaves the size to the client.
    w: u32,
    h: u32,
    /// Edges that stay put when the new size is committed.
    keep_right: bool = false,
    keep_bottom: bool = false,
    /// Where the content's corner goes with the new size.
    to: ?Point = null,
};

const Point = struct { x: i32, y: i32 };

pub const Window = struct {
    client: *Client,
    id: u32,
    title_buf: [p.max_title_bytes]u8 = undefined,
    title_len: usize = 0,
    /// Content corner on the output.
    x: i32 = 0,
    y: i32 = 0,
    /// Content size, once a buffer was shown.
    w: u32 = 0,
    h: u32 = 0,
    placed: bool = false,
    current: ?*Buffer = null,

    // Pending until commit.
    attached: bool = false,
    pending: ?*Buffer = null,
    damage: Region = .{},
    pending_min: ?p.Size = null,
    pending_max: ?p.Size = null,

    min: p.Size = .{ .width = 0, .height = 0 },
    max: p.Size = .{ .width = 0, .height = 0 },

    /// Sent, not acknowledged. At most one at a time: a newer wish waits in `want`.
    sent: ?ConfigureState = null,
    /// Acknowledged, not committed.
    acked: ?ConfigureState = null,
    want: ?struct { w: u32, h: u32, keep_right: bool = false, keep_bottom: bool = false, resizing: bool = false, to: ?Point = null, answer: bool = false } = null,
    told_resizing: bool = false,

    tile: arrange.Tile = .none,
    /// The content's place before it was maximised or put in a half.
    back: ?Rect = null,
    /// Minimised: it has its content, and is not on the screen.
    hidden: bool = false,

    /// The `close` sent and not acknowledged, and when; 0 for none.
    close_serial: u32 = 0,
    close_at: u64 = 0,
    /// Of the last `close` it acknowledged: what `close_state` may speak of.
    close_heard: u32 = 0,
    /// It did not acknowledge one in time, or its protocol version has none. The close button
    /// ends the client now.
    unresponsive: bool = false,

    /// The panel's own window: along the bottom edge, over all others, with nothing drawn
    /// around it.
    dock: ?p.PanelDock = null,
    /// Where in it there is something, in its own pixels; null: all of it. `next_shape` until the commit.
    shape: ?Rect = null,
    next_shape: ?p.PanelShape = null,
    /// What the panel calls it.
    number: u32 = 0,
    /// The panel knows of it, and has been told this of the focus; its title changed since.
    listed: bool = false,
    told_focused: bool = false,
    told_hidden: bool = false,
    title_due: bool = false,

    /// Committed since the last frame; owed a `frame_done`.
    frame_due: bool = false,
    /// In the frame being flipped to.
    frame_flying: bool = false,

    pub fn title(w: *const Window) []const u8 {
        return w.title_buf[0..w.title_len];
    }
    pub fn mapped(w: *const Window) bool {
        return w.current != null;
    }
    /// On the screen, if nothing covers it.
    pub fn shown(w: *const Window) bool {
        return w.mapped() and !w.hidden;
    }
    /// The panel's, higher than the bar: a menu or a question is open, and every click is for it.
    fn risen(w: *const Window) bool {
        const d = w.dock orelse return false;
        return w.shown() and w.h > d.reserve;
    }
    /// What of its content there is to see: all, but for a bar that says it is smaller. A click beside that is none
    /// of its, unless it is risen.
    fn seen(w: *const Window) Rect {
        const all = w.content();
        const s = w.shape orelse return all;
        return s.translate(w.x, w.y).intersect(all);
    }
    /// Its program is of a version that can say what it shows (`Compositor.describe`).
    pub fn tells(w: *const Window) bool {
        return w.client.session.version >= p.eventSince(.describe);
    }

    /// Its content's place once the program has drawn the last size it was asked for.
    fn settled(w: *const Window) Rect {
        const Next = struct { w: u32, h: u32, to: ?Point };
        const n: Next = if (w.want) |n| .{ .w = n.w, .h = n.h, .to = n.to } else if (w.sent orelse w.acked) |n| .{ .w = n.w, .h = n.h, .to = n.to } else return w.content();
        var r = w.content();
        if (n.to) |to| r = Rect.init(to.x, to.y, r.w, r.h);
        // 0: as large as the program likes.
        return if (n.w == 0) r else Rect.init(r.x, r.y, @intCast(n.w), @intCast(n.h));
    }

    pub fn content(w: *const Window) Rect {
        return Rect.init(w.x, w.y, @intCast(w.w), @intCast(w.h));
    }
};

const OutMessage = struct {
    bytes: []u8,
    fd: ?zwp.Fd = null,
    /// A pointer_motion, and for which window: a newer one replaces it.
    motion_for: u32 = 0,
};

const recent_serials = 32;

pub const Client = struct {
    /// The process's name for the connection, given back by `popClosed`.
    cookie: usize,
    /// What it calls itself: its own word.
    name_buf: [p.max_name_bytes]u8 = undefined,
    name_len: usize = 0,
    /// SO_PEERCRED's process, for the caller to set; 0: not known, and nobody's.
    pid: u32 = 0,
    /// The parent of `pid` as the connection was made, for the caller to set; 0: not known.
    parent: u32 = 0,
    /// A window of it has been on the screen.
    seen: bool = false,
    conn: zwp.Transport,
    session: zwp.ServerSession,
    windows: std.AutoHashMapUnmanaged(u32, *Window) = .empty,
    buffers: std.AutoHashMapUnmanaged(u32, *Buffer) = .empty,
    mapped_bytes: u64 = 0,
    out: std.ArrayList(OutMessage) = .empty,
    out_serial: u32 = 0,
    in_serial: u32 = 0,
    recent: [recent_serials]struct { serial: u32 = 0, at: u64 = 0 } = @splat(.{}),
    recent_next: usize = 0,
    /// Token bucket, in messages times 1e9.
    tokens: u128 = 0,
    tokens_at: u64 = 0,
    /// The panel: it may dock, and hears of the windows (`addPanel`).
    panel: bool = false,
    doomed: bool = false,
    reason: ?ErrorCode = null,
    closed: bool = false,
};

const Edges = struct {
    left: bool = false,
    right: bool = false,
    top: bool = false,
    bottom: bool = false,

    fn any(e: Edges) bool {
        return e.left or e.right or e.top or e.bottom;
    }
};

const Grab = union(enum) {
    none,
    /// A button went down in this window's content: it has the pointer until all are up.
    client: *Window,
    /// `from`: the place it has back if it is let go at an edge, `to`. It moves once the pointer went
    /// further than a click does.
    move: struct { win: *Window, dx: i32, dy: i32, px: i32, py: i32, from: Rect, to: arrange.Tile = .none, moving: bool = false },
    resize: struct { win: *Window, edges: Edges, px: i32, py: i32, w: u32, h: u32 },
    /// The close button went down. `since`: how long the pointer has been on it, null while off.
    close: struct { win: *Window, since: ?u64, warned: bool = false },
    /// Another of the title bar's buttons went down.
    tool: struct { win: *Window, tool: chrome_mod.Tool, over: bool = true },
};

pub const Compositor = struct {
    allocator: std.mem.Allocator,
    platform: Platform,
    backend: Backend,
    opts: Options,
    chrome: Chrome,
    clients: std.ArrayList(*Client) = .empty,
    /// Bottom to top. A docked window is the last.
    stack: std.ArrayList(*Window) = .empty,
    panel: ?*Client = null,
    dock: ?*Window = null,
    /// What the panel kept the others off when they were last arranged.
    reserved: u32 = 0,
    numbers: u32 = 0,
    /// Numbers of windows that are gone and that the panel still has to hear about: only of
    /// those it was told of, so no faster than those.
    gone: std.ArrayList(u32) = .empty,
    listed: usize = 0,
    next_list_at: u64 = 0,
    /// All windows are being asked to close.
    leaving: ?Leaving = null,
    focused: ?*Window = null,
    /// The program the panel, or the client `by`, started last: its next window to appear takes the
    /// keyboard, if the user has pressed nothing since.
    launch: ?struct { pid: u32, until: u64, by: ?*Client = null } = null,
    /// `pressed_at` when a client that is not the panel named one: each press is good for one.
    launch_press: ?u32 = null,
    /// The serial just before the last key or button that went down, wherever it went.
    pressed_at: u32 = 0,
    /// The serial of the last key that means "paste": whoever got it may read the clipboard, once.
    /// 0: nobody.
    paste: u32 = 0,
    /// The key for the panel's menu is down, and nothing else was pressed since.
    menu_key: bool = false,
    /// The window whose content is under the pointer, or that holds the pointer.
    hover: ?*Window = null,
    /// Where the pointer was in the window that was told last.
    told: struct { x: i32, y: i32 } = .{ .x = 0, .y = 0 },
    /// The window whose close button is under the pointer.
    close_hover: ?*Window = null,
    tool_hover: ?struct { win: *Window, tool: chrome_mod.Tool } = null,
    /// The last click on a title, by the window's number: the second soon after it, in
    /// the same place, is a double click.
    title_click: struct { number: u32 = 0, at: u64 = 0, x: i32 = 0, y: i32 = 0 } = .{},
    /// Alt+Tab, while Alt is down.
    switching: ?arrange.Switch = null,
    grab: Grab = .none,
    buttons: input_mod.KeySet = .{},
    /// Output pixels, 24.8.
    px: i32 = 0,
    py: i32 = 0,
    pointer_stale: bool = false,
    keys: keymap.State = .{},
    keys_down: input_mod.KeySet = .{},
    /// Keys whose press the focused window received: it alone gets their release.
    keys_told: input_mod.KeySet = .{},
    repeat: ?struct { code: u16, at: u64 } = null,
    clip_owner: ?*Client = null,
    clip_mimes: [p.max_mime_types][p.max_mime_bytes]u8 = undefined,
    clip_lens: [p.max_mime_types]u8 = undefined,
    clip_n: usize = 0,
    mark: ?mark_mod.Mark = null,
    cursor_image: backend_mod.CursorImage,
    cursor_custom: bool = false,
    cursor_hidden: bool = false,
    cursor_set_due: bool = true,
    cursor_move_due: bool = true,
    serial: u32 = 0,
    damage: Region = .{},
    history: zr.damage.History = .{},
    flip_at: ?u64 = null,
    /// Of a kiosk: nothing was presented yet, and since when that is so.
    unseen: bool = false,
    unseen_since: ?u64 = null,
    next_frame_at: u64 = 0,
    frames: u64 = 0,
    /// The backend is gone; the process should exit.
    lost: bool = false,
    /// Between `pause` and `goOn`.
    paused: bool = false,
    /// What was held down at `goOn`: nobody's until it has been let go.
    ignored: input_mod.KeySet = .{},

    pub fn init(allocator: std.mem.Allocator, platform: Platform, backend: Backend, opts: Options) !Compositor {
        var c = Compositor{
            .allocator = allocator,
            .platform = platform,
            .backend = backend,
            .opts = opts,
            .chrome = try Chrome.init(allocator, opts.theme, opts.kiosk),
            .cursor_image = backend_mod.arrow(opts.theme.scale),
            .keys = .{ .altgr = if (opts.layout) |l| l.altgr else false },
        };
        if (opts.kiosk) {
            c.unseen = true;
            c.opts.limits.max_clients = 1;
            c.opts.limits.objects.max_windows = 1;
        }
        const s = backend.size();
        c.px = @intCast(s.w / 2 * 256);
        c.py = @intCast(s.h / 2 * 256);
        c.damage.add(c.screen());
        c.chrome.prepare(s.w, s.h);
        c.mark = switch (opts.mark) {
            .none => null,
            .login => .login(allocator, opts.less_motion),
            .welcome => |t| .welcome(allocator, opts.less_motion, t),
        };
        c.placeMark();
        return c;
    }

    fn placeMark(c: *Compositor) void {
        const s = c.backend.size();
        if (c.mark) |*m| m.place(s.w, s.h, if (c.opts.login_scale > 0) c.opts.login_scale else c.opts.theme.scale);
    }

    /// Of a login screen: a password is being checked, and it was refused. Only the mark shows it.
    pub fn attemptBegan(c: *Compositor, now: u64) void {
        if (c.mark) |*m| m.attempt(now);
    }
    pub fn attemptRefused(c: *Compositor, now: u64) void {
        if (c.mark) |*m| m.refused(now);
    }

    /// Whoever names a window by its number may mean one that has ended since: no other window gets that number
    /// until 2^32 have been made, and none has 0 or that of a window that is still there.
    fn nextNumber(c: *Compositor) u32 {
        while (true) {
            c.numbers +%= 1;
            if (c.numbers == 0) continue;
            for (c.stack.items) |w| {
                if (w.number == c.numbers) break;
            } else return c.numbers;
        }
    }

    /// The window with this `number`, above the others and with the keyboard: for the process that runs
    /// this. A client has no way to ask for it. False: there is no such window, or it shows nothing.
    pub fn activate(c: *Compositor, number: u32) bool {
        if (c.paused) return false;
        for (c.stack.items) |w| if (w.number == number and w.dock == null and w.mapped() and !w.client.doomed) {
            // A program that is still starting does not take it away again.
            c.launch = null;
            c.bring(w);
            return true;
        };
        return false;
    }

    /// Ask the window with this `number` what it shows: the client writes it into the memory of `fd`,
    /// which is closed here in any case (`zui.describe`). For the process that runs this, as
    /// `activate`. False: there is no such window, it is minimised, or its client is of a
    /// version that cannot tell. A window over it, the panel, or Alt+Tab's list (`switcherBox`) is not
    /// taken into account, nor does the client know of it: whoever asks has to leave out what is covered.
    pub fn describe(c: *Compositor, number: u32, fd: zwp.Fd) bool {
        if (!c.paused) for (c.stack.items) |w| if (w.number == number and w.shown() and !w.client.doomed and w.tells()) {
            c.sendFd(w.client, w.id, .describe, fd);
            return true;
        };
        c.platform.close(fd);
        return false;
    }

    /// The display and the inputs are somebody else's until `goOn`: another program of the seat asks something.
    /// The clients are told that every key and button is up, and run on; what they draw is kept for later. Until
    /// then the backend is not called, but for its size.
    pub fn pause(c: *Compositor, now: u64) void {
        defer c.sweep();
        if (c.paused) return;
        // Nobody can answer a window now, and nothing may end while nobody is there.
        c.stay(if (c.leaving) |l| l.window else 0);
        _ = c.endSwitch(false);
        switch (c.grab) {
            .client => |w| {
                // Let go far outside of it: over a button of the client's it would be a click.
                const away = -(1 << 24);
                c.send(w.client, w.id, .{ .pointer_motion = .{ .x = away, .y = away } });
                for (0..input_mod.key_count) |code| if (c.buttons.isSet(@intCast(code))) {
                    const serial = c.nextSerial();
                    remember(w.client, serial, now);
                    c.send(w.client, w.id, .{ .pointer_button = .{ .serial = serial, .button = @intCast(code), .state = .released } });
                };
            },
            .resize => c.dragResize(false),
            .move, .close, .tool, .none => {},
        }
        c.grab = .none;
        c.setHover(null);
        c.setCloseHover(null);
        c.setToolHover(null, .minimise);
        if (c.focused) |f| c.send(f.client, f.id, .focus_out);
        c.endKeys();
        for (0..input_mod.key_count) |code| if (c.keys_down.isSet(@intCast(code))) c.keys.update(@intCast(code), false);
        c.keys_down = .{};
        c.buttons = .{};
        c.menu_key = false;
        c.paste = 0;
        c.title_click = .{};
        // The frame on its way is never reported; whoever waits for it gets the first one after.
        c.flip_at = null;
        for (c.stack.items) |w| if (w.frame_flying) {
            w.frame_flying = false;
            w.frame_due = true;
        };
        c.paused = true;
    }

    /// The display is back, with new buffers and maybe another size. `held`: every key and button that is down
    /// now. Whoever pressed it meant another program.
    pub fn goOn(c: *Compositor, held: *const input_mod.KeySet, now: u64) void {
        if (!c.paused) return;
        c.paused = false;
        c.ignored = held.*;
        c.outputResized();
        c.cursor_set_due = true;
        c.next_frame_at = now;
        const f = c.focused orelse return;
        c.send(f.client, f.id, .focus_in);
        c.sendSelection(f.client);
    }

    /// Everything in another look, the clients' windows too: each is told its name.
    pub fn setTheme(c: *Compositor, theme: chrome_mod.Theme, name: []const u8) void {
        defer c.sweep();
        const scale = c.opts.theme.scale;
        c.opts.theme = theme;
        // The sizes of everything there is are by it.
        c.opts.theme.scale = scale;
        c.opts.theme_name = name;
        const before = c.chrome.metrics;
        c.chrome.setTheme(c.opts.theme);
        const s = c.backend.size();
        c.chrome.prepare(s.w, s.h);
        c.addDamage(c.screen());
        for (c.clients.items) |cl| c.sendTheme(cl);
        if (std.meta.eql(before, c.chrome.metrics)) return;
        for (c.stack.items) |w| if (w.placed and w.dock == null) {
            if (w.tile != .none) c.retile(w) else if (!c.opts.kiosk) c.keepReachable(w);
        };
        c.pointer_stale = true;
    }

    fn sendTheme(c: *Compositor, cl: *Client) void {
        if (c.opts.theme_name.len == 0 or cl.session.version < p.eventSince(.theme)) return;
        c.send(cl, 0, .{ .theme = .{ .name = c.opts.theme_name } });
    }

    /// The locks as the keyboards have them, from whoever runs this: they may have changed while it had no keys.
    pub fn setLocks(c: *Compositor, caps: bool, num: bool) void {
        c.keys.caps = caps;
        c.keys.num = num;
    }

    /// Another keyboard layout from the next key on; null: "us".
    pub fn setLayout(c: *Compositor, layout: ?*const keymap.Layout) void {
        c.opts.layout = layout;
        c.keys.altgr = if (layout) |l| l.altgr else false;
    }

    pub fn deinit(c: *Compositor) void {
        if (c.mark) |*m| m.deinit();
        for (c.clients.items) |cl| cl.doomed = true;
        c.sweep();
        while (c.popClosed()) |_| {}
        c.clients.deinit(c.allocator);
        c.stack.deinit(c.allocator);
        c.gone.deinit(c.allocator);
        c.chrome.deinit();
    }

    pub fn screen(c: *const Compositor) Rect {
        const s = c.backend.size();
        return Rect.init(0, 0, @intCast(s.w), @intCast(s.h));
    }

    /// What windows are placed in and kept within reach of: the output but for the panel.
    fn workArea(c: *const Compositor) Rect {
        const s = c.screen();
        const d = c.dock orelse return s;
        if (!d.mapped()) return s;
        return Rect.init(0, 0, s.w, @max(0, s.h - @as(i32, @intCast(@min(d.dock.?.reserve, p.max_dimension)))));
    }

    /// Where every click is the panel's, whatever else can be seen there: its bar, and with a menu or a question open
    /// all of the screen. For the process that runs this: nothing there is to be offered for a click. Null: nowhere.
    pub fn panelTakes(c: *const Compositor) ?Rect {
        const d = c.dock orelse return null;
        if (!d.shown()) return null;
        return if (d.risen()) c.screen() else d.seen().intersect(c.screen());
    }

    /// The panel came, went or needs other room: what is drawn by that area is elsewhere now.
    fn areaChanged(c: *Compositor) void {
        if (c.switching != null or (c.grab == .move and c.grab.move.to != .none)) c.addDamage(c.screen());
    }

    /// Everything drawn for a window.
    fn outer(c: *const Compositor, w: *const Window) Rect {
        return if (w.dock != null) w.seen() else c.chrome.outer(w.content());
    }

    // ---- connections ------------------------------------------------------------------

    pub const AddError = error{ WrongUser, TooManyClients, OutOfMemory };

    /// The panel's connection. That it is the panel's is the caller's word: it comes to the
    /// process by another way than the socket everyone may connect to. One at a time, and none
    /// in kiosk.
    pub fn addPanel(c: *Compositor, conn: zwp.Transport, cookie: usize, now: u64) error{ NoPanelHere, TooManyClients, OutOfMemory }!*Client {
        if (c.opts.kiosk or c.panel != null) return error.NoPanelHere;
        const cl = c.addClient(conn, cookie, c.opts.session_uid, now) catch |e| return switch (e) {
            error.WrongUser => unreachable,
            error.TooManyClients, error.OutOfMemory => |x| x,
        };
        cl.panel = true;
        c.panel = cl;
        return cl;
    }

    /// A new connection whose SO_PEERCRED uid is `peer_uid`. On an error the caller closes it.
    pub fn addClient(c: *Compositor, conn: zwp.Transport, cookie: usize, peer_uid: u32, now: u64) AddError!*Client {
        if (!access.peerAllowed(peer_uid, c.opts.session_uid)) return error.WrongUser;
        if (c.clients.items.len >= c.opts.limits.max_clients) return error.TooManyClients;
        const cl = try c.allocator.create(Client);
        errdefer c.allocator.destroy(cl);
        cl.* = .{
            .cookie = cookie,
            .conn = conn,
            .session = zwp.ServerSession.init(c.allocator, c.opts.limits.objects) catch return error.OutOfMemory,
            .tokens = @as(u128, c.opts.limits.message_burst) * std.time.ns_per_s,
            .tokens_at = now,
        };
        errdefer cl.session.deinit(c.allocator);
        try c.clients.append(c.allocator, cl);
        return cl;
    }

    /// The next connection to close, by cookie. Its client is gone after this.
    pub fn popClosed(c: *Compositor) ?usize {
        for (c.clients.items, 0..) |cl, i| {
            if (!cl.closed) continue;
            const cookie = cl.cookie;
            _ = c.clients.orderedRemove(i);
            cl.session.deinit(c.allocator);
            cl.windows.deinit(c.allocator);
            cl.buffers.deinit(c.allocator);
            cl.out.deinit(c.allocator);
            c.allocator.destroy(cl);
            return cookie;
        }
        return null;
    }

    /// Handle what the client sent, up to a turn's worth. The process polls level-triggered,
    /// so what is left over brings it back.
    pub fn clientReadable(c: *Compositor, cl: *Client, now: u64) void {
        defer c.sweep();
        var n: usize = 0;
        while (!cl.doomed and n < messages_per_turn) : (n += 1) {
            var buf: [zwp.wire.max_message_size]u8 align(8) = undefined;
            var fds: [zwp.transport.max_fds_per_datagram]zwp.Fd = undefined;
            const r = cl.conn.recv(&buf, &fds) catch |e| switch (e) {
                error.WouldBlock => return,
                error.Closed => {
                    cl.doomed = true;
                    return;
                },
            };
            c.message(cl, r, &buf, fds[0..r.fd_count], now);
        }
    }

    fn message(c: *Compositor, cl: *Client, r: zwp.transport.Received, buf: []const u8, fds: []const zwp.Fd, now: u64) void {
        // Until a handler takes a descriptor it is closed here, whatever goes wrong.
        var taken = false;
        defer if (!taken) for (fds) |fd| c.platform.close(fd);
        if (!c.takeToken(cl, now)) return fail(cl, .message_rate_exceeded);
        if (r.truncated) return fail(cl, .too_long);
        if (r.fds_truncated) return fail(cl, .fd_count_mismatch);
        if (r.len >= zwp.wire.header_size) cl.in_serial = zwp.Header.read(buf[0..zwp.wire.header_size]).serial;
        var scratch: zwp.Scratch = .{};
        const d = cl.session.receive(buf[0..r.len], fds.len, &scratch) catch |e| return fail(cl, zwp.errors.code(e));
        c.request(cl, d.header.object_id, d.body, fds, &taken, now) catch |e| switch (e) {
            error.OutOfMemory => fail(cl, .no_resources),
        };
    }

    fn takeToken(c: *Compositor, cl: *Client, now: u64) bool {
        const l = c.opts.limits;
        const cap = @as(u128, l.message_burst) * std.time.ns_per_s;
        cl.tokens = @min(cap, cl.tokens + @as(u128, now -| cl.tokens_at) * l.message_rate);
        cl.tokens_at = @max(now, cl.tokens_at);
        if (cl.tokens < std.time.ns_per_s) return false;
        cl.tokens -= std.time.ns_per_s;
        return true;
    }

    /// End this client's connection, and no other, at the end of the call.
    fn fail(cl: *Client, code: ErrorCode) void {
        if (cl.doomed) return;
        cl.doomed = true;
        cl.reason = code;
    }

    /// Tear down every client marked since the last sweep. Losing a window can move focus,
    /// and telling the next client can fail in turn, hence the loop.
    fn sweep(c: *Compositor) void {
        var again = true;
        while (again) {
            again = false;
            for (c.clients.items) |cl| {
                if (!cl.doomed or cl.closed) continue;
                cl.closed = true;
                again = true;
                if (cl.reason) |code| {
                    var buf: [64]u8 = undefined;
                    cl.out_serial +%= 1;
                    const ev: p.Event = .{ .protocol_error = .{ .code = @intFromEnum(code), .object_id = 0, .message_serial = cl.in_serial } };
                    zwp.transport.sendEvent(cl.conn, &buf, 0, cl.out_serial, ev, &.{}) catch {};
                }
                if (c.clip_owner == cl) c.clearClipboard();
                if (c.launch) |l| if (l.by == cl) {
                    c.launch = null;
                };
                if (c.panel == cl) {
                    c.panel = null;
                    c.leaving = null;
                    c.gone.clearRetainingCapacity();
                    c.listed = 0;
                    for (c.stack.items) |w| w.listed = false;
                }
                while (true) {
                    var it = cl.windows.valueIterator();
                    const w = it.next() orelse break;
                    c.destroyWindow(w.*);
                }
                while (true) {
                    var it = cl.buffers.valueIterator();
                    const b = it.next() orelse break;
                    c.destroyBuffer(b.*);
                }
                for (cl.out.items) |m| c.freeMessage(m);
                cl.out.clearRetainingCapacity();
            }
        }
        if (c.pointer_stale) c.repick();
        // Repicking sends events, which can doom a client whose queue is full.
        for (c.clients.items) |cl| if (cl.doomed and !cl.closed) return c.sweep();
    }

    // ---- sending ----------------------------------------------------------------------

    /// Queue or send an event. `fd` is closed once sent or given up on.
    fn sendFd(c: *Compositor, cl: *Client, object: u32, ev: p.Event, fd: ?zwp.Fd) void {
        var keep_fd = false;
        defer if (!keep_fd) if (fd) |f| c.platform.close(f);
        if (cl.doomed) return;
        var buf: [zwp.wire.max_message_size]u8 = undefined;
        cl.out_serial +%= 1;
        // Typed text may be a password: no copy outlives its sending.
        defer if (ev == .key) std.crypto.secureZero(u8, &buf);
        const bytes = zwp.encodeEvent(&buf, object, cl.out_serial, ev) catch return fail(cl, .no_resources);
        const one = [1]zwp.Fd{fd orelse 0};
        const fds: []const zwp.Fd = if (fd != null) &one else &.{};
        if (cl.out.items.len == 0) {
            if (cl.conn.send(bytes, fds)) |_| return else |e| switch (e) {
                error.WouldBlock => {},
                else => {
                    cl.doomed = true;
                    return;
                },
            }
        }
        const motion: u32 = if (ev == .pointer_motion) object else 0;
        if (motion != 0 and cl.out.items.len > 0) {
            // Only the newest position matters to a client that is behind.
            const last = &cl.out.items[cl.out.items.len - 1];
            if (last.motion_for == motion and last.bytes.len == bytes.len) {
                @memcpy(last.bytes, bytes);
                return;
            }
        }
        if (cl.out.items.len >= c.opts.limits.out_queue) {
            cl.doomed = true;
            return;
        }
        const copy = c.allocator.dupe(u8, bytes) catch return fail(cl, .no_resources);
        cl.out.append(c.allocator, .{ .bytes = copy, .fd = fd, .motion_for = motion }) catch {
            c.allocator.free(copy);
            return fail(cl, .no_resources);
        };
        keep_fd = true;
    }

    fn send(c: *Compositor, cl: *Client, object: u32, ev: p.Event) void {
        c.sendFd(cl, object, ev, null);
    }

    fn freeMessage(c: *Compositor, m: OutMessage) void {
        std.crypto.secureZero(u8, m.bytes);
        c.allocator.free(m.bytes);
        if (m.fd) |f| c.platform.close(f);
    }

    pub fn wantsWrite(cl: *const Client) bool {
        return cl.out.items.len > 0;
    }

    /// The connection takes data again: send what waited.
    pub fn clientWritable(c: *Compositor, cl: *Client) void {
        defer c.sweep();
        var n: usize = 0;
        while (n < cl.out.items.len and !cl.doomed) {
            const m = cl.out.items[n];
            const one = [1]zwp.Fd{m.fd orelse 0};
            cl.conn.send(m.bytes, if (m.fd != null) &one else &.{}) catch |e| {
                if (e != error.WouldBlock) cl.doomed = true;
                break;
            };
            c.freeMessage(m);
            n += 1;
        }
        const left = cl.out.items.len - n;
        std.mem.copyForwards(OutMessage, cl.out.items[0..left], cl.out.items[n..]);
        cl.out.items.len = left;
    }

    fn nextSerial(c: *Compositor) u32 {
        c.serial +%= 1;
        if (c.serial == 0) c.serial = 1;
        return c.serial;
    }

    /// Remember a key or button event's serial: proof the user acted in this client. Entering
    /// or leaving with the pointer is not an act, so those serials are not remembered.
    fn remember(cl: *Client, serial: u32, now: u64) void {
        cl.recent[cl.recent_next] = .{ .serial = serial, .at = now };
        cl.recent_next = (cl.recent_next + 1) % recent_serials;
    }

    /// `serial` is one this client received with a key or button event, not long ago, and the
    /// client has the focus.
    fn mayAct(c: *const Compositor, cl: *const Client, serial: u32, now: u64) bool {
        const f = c.focused orelse return false;
        return f.client == cl and c.acted(cl, serial, now);
    }

    /// The same without the focus: the panel is clicked without taking it.
    fn acted(c: *const Compositor, cl: *const Client, serial: u32, now: u64) bool {
        if (serial == 0) return false;
        for (cl.recent) |r| {
            if (r.serial == serial) return now -| r.at <= c.opts.serial_lifetime_ns;
        }
        return false;
    }

    // ---- requests ---------------------------------------------------------------------

    fn request(c: *Compositor, cl: *Client, object: u32, req: p.Request, fds: []const zwp.Fd, taken: *bool, now: u64) error{OutOfMemory}!void {
        switch (req) {
            .hello => |m| {
                cl.name_len = m.client_name.len;
                @memcpy(cl.name_buf[0..m.client_name.len], m.client_name);
                c.send(cl, 0, cl.session.welcome(c.opts.theme.scale, if (c.opts.layout) |l| l.name else keymap.name));
                c.sendTheme(cl);
            },
            .window_create => |m| {
                try cl.windows.ensureUnusedCapacity(c.allocator, 1);
                const w = try c.allocator.create(Window);
                errdefer c.allocator.destroy(w);
                w.* = .{ .client = cl, .id = m.new_id, .number = c.nextNumber() };
                try c.stack.insert(c.allocator, c.stackTop(), w);
                cl.windows.putAssumeCapacity(m.new_id, w);
                // The panel's is told its size when it docks.
                if (!cl.panel) c.configure(w, .{ .serial = 0, .w = 0, .h = 0 }, false);
            },
            .window_destroy => c.destroyWindow(cl.windows.get(object).?),
            .set_title => |m| {
                const w = cl.windows.get(object).?;
                w.title_len = zwp.sanitizeTitle(m.title, &w.title_buf).len;
                w.title_due = true;
                c.damageTitle(w);
                c.damageSwitch();
            },
            .set_min_size => |m| cl.windows.get(object).?.pending_min = m,
            .set_max_size => |m| cl.windows.get(object).?.pending_max = m,
            .buffer_create => |m| try c.createBuffer(cl, m, fds[0]),
            .buffer_destroy => c.destroyBuffer(cl.buffers.get(object).?),
            .attach => |m| {
                const w = cl.windows.get(object).?;
                const b: ?*Buffer = if (m.buffer == 0) null else cl.buffers.get(m.buffer).?;
                if (b) |x| use(x);
                if (w.pending) |old| c.unuse(old);
                w.pending = b;
                w.attached = true;
            },
            .damage => |m| {
                const w = cl.windows.get(object).?;
                for (m.rects) |r| w.damage.add(Rect.init(r.x, r.y, r.width, r.height));
            },
            .commit => c.commit(cl.windows.get(object).?, now),
            .ack_configure => |m| {
                const w = cl.windows.get(object).?;
                const s = w.sent orelse return fail(cl, .bad_configure_serial);
                if (s.serial != m.serial) return fail(cl, .bad_configure_serial);
                w.acked = s;
                w.sent = null;
            },
            .ack_close => |m| {
                const w = cl.windows.get(object).?;
                if (w.close_serial == 0 or w.close_serial != m.serial) return fail(cl, .bad_close_serial);
                w.close_serial = 0;
                w.close_heard = m.serial;
                if (w.unresponsive) {
                    w.unresponsive = false;
                    c.damageTitle(w);
                }
                if (c.leaving) |*l| if (l.window == w.number and l.state == .silent) {
                    l.state = .asked;
                    l.since = now;
                };
            },
            .close_state => |m| {
                const w = cl.windows.get(object).?;
                // Of an earlier `close` it says nothing any more.
                if (m.serial == 0 or m.serial != w.close_heard) return;
                const l = if (c.leaving) |*l| l else return;
                if (l.window == w.number) l.said = m.state;
                c.leaveTick(now);
            },
            .panel_close_all => |m| {
                if (!cl.panel) return fail(cl, .not_panel);
                if (!c.acted(cl, m.serial, now)) return c.tellLeaving(0, .kept);
                if (c.paused) return c.tellLeaving(0, .kept);
                if (c.leaving) |l| {
                    if (l.state == .asking) if (c.listedWindow(l.window)) |w| c.bring(w);
                    return c.tellLeaving(l.window, switch (l.state) {
                        .asked => return,
                        .asking => .asking,
                        .silent => .silent,
                    });
                }
                c.leaving = .{ .since = now };
                c.leaveTick(now);
            },
            .panel_keep => {
                if (!cl.panel) return fail(cl, .not_panel);
                c.leaving = null;
            },
            .panel_end_window => |m| {
                if (!cl.panel) return fail(cl, .not_panel);
                const l = c.leaving orelse return;
                // What it says after it was named does not save it from the user's word.
                if (!l.named or l.window != m.window or !c.acted(cl, m.serial, now)) return;
                if (c.listedWindow(m.window)) |w| fail(w.client, .closed_by_user);
            },
            .request_raise => |m| {
                const w = cl.windows.get(object).?;
                if (w.mapped() and w.dock == null and c.mayAct(cl, m.serial, now)) c.bring(w);
            },
            .panel_dock => |m| {
                const w = cl.windows.get(object).?;
                if (!cl.panel or (c.dock orelse w) != w) return fail(cl, .not_panel);
                const first = w.dock == null;
                w.dock = m;
                c.areaChanged();
                if (first) {
                    c.dock = w;
                    const i = std.mem.indexOfScalar(*Window, c.stack.items, w).?;
                    std.mem.rotate(*Window, c.stack.items[i..], 1);
                    const s = c.dockSize(w);
                    c.configure(w, .{ .serial = 0, .w = s.width, .h = s.height }, false);
                } else {
                    c.wantDock(w);
                    // The panel waits for the size it gets, also when it is the one it has.
                    if (w.want) |*want| want.answer = true;
                    c.pushWant(w);
                }
            },
            .panel_shape => |m| {
                const w = cl.windows.get(object).?;
                if (!cl.panel or w.dock == null) return fail(cl, .not_panel);
                w.next_shape = m;
            },
            .panel_activate => |m| {
                if (!cl.panel) return fail(cl, .not_panel);
                if (!c.acted(cl, m.serial, now)) return;
                for (c.stack.items) |w| if (w.listed and w.number == m.window and w.mapped()) {
                    return c.bring(w);
                };
            },
            .panel_launch => |m| {
                if (!cl.panel) return fail(cl, .not_panel);
                // The choice must be the last thing the user did.
                if (m.pid == 0 or !c.acted(cl, m.serial, now) or m.serial -% c.pressed_at > 1 << 31) return;
                c.launch = .{ .pid = m.pid, .until = now + c.opts.launch_ns };
            },
            .launch => |m| {
                if (m.pid == 0 or cl.pid == 0 or !c.mayAct(cl, m.serial, now) or m.serial -% c.pressed_at > 1 << 31) return;
                if (c.launch_press == c.pressed_at) return;
                c.launch_press = c.pressed_at;
                c.launch = .{ .pid = m.pid, .until = now + c.opts.launch_ns, .by = cl };
            },
            .clipboard_offer => |m| {
                if (!c.mayAct(cl, m.serial, now)) return;
                c.clip_owner = if (m.mime_types.len == 0) null else cl;
                c.clip_n = m.mime_types.len;
                for (m.mime_types, 0..) |mt, i| {
                    @memcpy(c.clip_mimes[i][0..mt.len], mt);
                    c.clip_lens[i] = @intCast(mt.len);
                }
                c.sendSelection(cl);
            },
            .clipboard_request => |m| {
                // Only for what the user pressed to paste: any other key is no leave to read what
                // was copied elsewhere.
                if (m.serial != c.paste or !c.mayAct(cl, m.serial, now)) return;
                const owner = c.clip_owner orelse return;
                for (0..c.clip_n) |i| {
                    if (!std.mem.eql(u8, c.clip_mimes[i][0..c.clip_lens[i]], m.mime)) continue;
                    taken.* = true;
                    c.paste = 0;
                    c.sendFd(owner, 0, .{ .clipboard_send = .{ .mime = m.mime } }, fds[0]);
                    return;
                }
            },
            .set_cursor => |m| {
                const h = c.hover orelse return;
                if (h.client != cl) return;
                if (m.buffer == 0) {
                    c.cursor_hidden = true;
                    c.cursor_custom = true;
                    c.cursor_set_due = true;
                    return;
                }
                const s = cl.buffers.get(m.buffer).?.surface;
                const dim = backend_mod.cursor_dim;
                if (s.width > dim or s.height > dim or m.hot_x < 0 or m.hot_y < 0 or m.hot_x >= s.width or m.hot_y >= s.height) {
                    return fail(cl, .size_too_large);
                }
                c.cursor_image = .{ .hot_x = @intCast(m.hot_x), .hot_y = @intCast(m.hot_y) };
                const plane = zr.Surface{ .pixels = &c.cursor_image.pixels, .width = dim, .height = dim, .stride = dim };
                blitContent(plane, 0, 0, cl.buffers.get(m.buffer).?, plane.bounds(), .src);
                // The image is copied, so the client may reuse the buffer at once.
                if (cl.buffers.get(m.buffer).?.uses == 0) c.send(cl, m.buffer, .buffer_release);
                c.cursor_hidden = false;
                c.cursor_custom = true;
                c.cursor_set_due = true;
            },
        }
    }

    // ---- buffers ----------------------------------------------------------------------

    fn createBuffer(c: *Compositor, cl: *Client, m: p.BufferCreate, fd: zwp.Fd) error{OutOfMemory}!void {
        const info = c.platform.inspect(fd) catch return fail(cl, .buffer_not_sealed);
        if (!info.shrink_sealed) return fail(cl, .buffer_not_sealed);
        zwp.validateBufferLayout(m, info.size) catch |e| return fail(cl, zwp.errors.code(e));
        const page = platform_mod.page_size;
        const start = m.offset / page * page;
        const len = std.mem.alignForward(u64, m.offset - start + @as(u64, m.stride) * m.height, page);
        if (len > c.opts.limits.mapped_bytes - cl.mapped_bytes) return fail(cl, .mapped_bytes_exceeded);
        try cl.buffers.ensureUnusedCapacity(c.allocator, 1);
        const b = try c.allocator.create(Buffer);
        const map = c.platform.map(fd, start, @intCast(len)) catch {
            c.allocator.destroy(b);
            return fail(cl, .map_failed);
        };
        // Offsets are multiples of 4, so the pixels are aligned.
        const px: [*]zr.Pixel = @ptrCast(@alignCast(@constCast(map.ptr) + @as(usize, @intCast(m.offset - start))));
        const n = (@as(usize, m.height) - 1) * (m.stride / 4) + m.width;
        b.* = .{
            .client = cl,
            .id = m.new_id,
            .map = map,
            .surface = .{ .pixels = px[0..n], .width = m.width, .height = m.height, .stride = m.stride / 4 },
            .is_opaque = m.format == .xrgb8888,
        };
        cl.mapped_bytes += len;
        cl.buffers.putAssumeCapacity(m.new_id, b);
    }

    fn unref(c: *Compositor, b: *Buffer) void {
        b.refs -= 1;
        if (b.refs > 0) return;
        b.client.mapped_bytes -= b.map.len;
        c.platform.unmap(b.map);
        c.allocator.destroy(b);
    }

    /// The client gives the buffer up. What a window still shows of it stays mapped, and
    /// counted, until the window shows something else.
    fn destroyBuffer(c: *Compositor, b: *Buffer) void {
        _ = b.client.buffers.remove(b.id);
        b.named = false;
        c.unref(b);
    }

    fn use(b: *Buffer) void {
        b.refs += 1;
        b.uses += 1;
    }

    /// No longer read for this window; released to the client when nothing else reads it.
    fn unuse(c: *Compositor, b: *Buffer) void {
        b.uses -= 1;
        if (b.uses == 0 and b.named) c.send(b.client, b.id, .buffer_release);
        c.unref(b);
    }

    // ---- windows ----------------------------------------------------------------------

    fn configure(c: *Compositor, w: *Window, s: ConfigureState, resizing: bool) void {
        var st = s;
        st.serial = c.nextSerial();
        w.sent = st;
        w.told_resizing = resizing;
        c.send(w.client, w.id, .{ .configure = .{
            .serial = st.serial,
            .width = st.w,
            .height = st.h,
            .states = .{ .activated = c.focused == w, .resizing = resizing },
        } });
    }

    fn dockSize(c: *const Compositor, w: *const Window) p.Size {
        const s = c.screen();
        const d = w.dock.?;
        const h: u32 = @intCast(s.h);
        return .{ .width = @intCast(s.w), .height = if (d.height == 0) h else @min(d.height, h) };
    }

    fn wantDock(c: *Compositor, w: *Window) void {
        const s = c.dockSize(w);
        const answer = if (w.want) |old| old.answer else false;
        w.want = .{ .w = s.width, .h = s.height, .answer = answer };
    }

    /// The panel's window goes where the panel goes; while it is higher than what it reserves
    /// it has the keyboard, and then the window that had it before gets it back.
    fn commitDock(c: *Compositor, w: *Window, was_mapped: bool) void {
        const open = w.risen();
        if (open) c.setFocus(w) else if (c.focused == w) c.setFocus(c.topmost(w));
        const reserve = if (w.mapped()) w.dock.?.reserve else 0;
        if (w.mapped() == was_mapped and reserve == c.reserved) return;
        c.reserved = reserve;
        c.areaChanged();
        for (c.stack.items) |o| if (o.placed and o != w) {
            if (o.tile != .none) {
                c.retile(o);
                continue;
            }
            const before = c.outer(o);
            c.keepReachable(o);
            if (!o.shown() or c.outer(o).eql(before)) continue;
            c.addDamage(before);
            c.addDamage(c.outer(o));
        };
    }

    /// Send the size wanted, once the client has dealt with the last one.
    fn pushWant(c: *Compositor, w: *Window) void {
        const want = w.want orelse return;
        if (w.sent != null or w.acked != null or !w.mapped()) return;
        w.want = null;
        if (!want.answer and want.w == w.w and want.h == w.h and want.resizing == w.told_resizing) return if (want.to) |to| c.moveTo(w, to);
        c.configure(w, .{ .serial = 0, .w = want.w, .h = want.h, .keep_right = want.keep_right, .keep_bottom = want.keep_bottom, .to = want.to }, want.resizing);
    }

    fn commit(c: *Compositor, w: *Window, now: u64) void {
        const cl = w.client;
        const next = if (w.attached) w.pending else w.current;
        if (next) |b| {
            const bw = b.surface.width;
            const bh = b.surface.height;
            if (w.acked) |a| {
                if (a.w != 0 and (a.w != bw or a.h != bh)) return fail(cl, .configure_size_mismatch);
            } else if (w.w == 0) {
                return fail(cl, .not_configured);
            } else if (bw != w.w or bh != w.h) {
                return fail(cl, .configure_size_mismatch);
            }
        }
        if (w.pending_min) |m| w.min = m;
        if (w.pending_max) |m| w.max = m;
        w.pending_min = null;
        w.pending_max = null;

        const was_mapped = w.mapped();
        const old_outer = c.outer(w);
        var whole = false;
        if (next) |b| {
            if (w.acked) |a| {
                const right = w.x + @as(i32, @intCast(w.w));
                const bottom = w.y + @as(i32, @intCast(w.h));
                whole = b.surface.width != w.w or b.surface.height != w.h;
                w.w = b.surface.width;
                w.h = b.surface.height;
                if (a.keep_right) w.x = right - @as(i32, @intCast(w.w));
                if (a.keep_bottom) w.y = bottom - @as(i32, @intCast(w.h));
                if (a.to) |to| {
                    whole = true;
                    w.x = to.x;
                    w.y = to.y;
                    if (w.tile == .none) c.keepReachable(w);
                }
                if (w.dock != null) {
                    w.x = 0;
                    w.y = c.screen().h - @as(i32, @intCast(w.h));
                    w.placed = true;
                }
                w.acked = null;
            }
        }
        if (w.next_shape) |s| {
            w.next_shape = null;
            const shape: ?Rect = if (s.width == 0 or s.height == 0) null else Rect.init(@intCast(s.x), @intCast(s.y), @intCast(s.width), @intCast(s.height));
            if (!std.meta.eql(shape, w.shape)) {
                w.shape = shape;
                whole = true;
            }
        }
        if (w.attached) {
            const old = w.current;
            w.current = w.pending;
            w.pending = null;
            w.attached = false;
            if (old) |o| c.unuse(o);
        }
        const now_mapped = w.mapped();
        if (now_mapped != was_mapped or whole) {
            if (was_mapped and !w.hidden) c.addDamage(old_outer);
            if (!now_mapped) w.hidden = false;
            if (now_mapped) {
                if (!w.placed) c.place(w);
                if (!w.hidden) c.addDamage(c.outer(w));
            }
            c.pointer_stale = true;
        } else if (w.shown()) {
            for (w.damage.slice()) |r| {
                c.addDamage(r.intersect(Rect.init(0, 0, @intCast(w.w), @intCast(w.h))).translate(w.x, w.y));
            }
        }
        w.damage.clear();
        w.frame_due = true;
        if (was_mapped and !now_mapped) {
            c.unlist(w);
            c.lose(w);
        }
        if (w.dock != null) c.commitDock(w, was_mapped) else if (now_mapped and !was_mapped) c.focusNew(w, now);
        if (w.dock == null and now_mapped and !was_mapped) if (c.mark) |*m| if (!m.at.intersect(c.outer(w)).isEmpty()) m.dismiss(now);
        c.pushWant(w);
    }

    /// The first position of a window: where it covers least of the others, the first such
    /// place in reading order.
    fn place(c: *Compositor, w: *Window) void {
        const s: i32 = c.opts.theme.scale;
        const scr = c.workArea();
        const m = c.chrome.metrics;
        const size = c.outer(w);
        if (c.opts.kiosk) {
            w.x = @divTrunc(scr.w - size.w, 2);
            w.y = @divTrunc(scr.h - size.h, 2);
            w.placed = true;
            return;
        }
        // A little in from the corner, but nearer where it would reach under the panel for that.
        const in = 24 * s;
        const from_x = if (size.w <= scr.w) @min(in, scr.w - size.w) else in;
        const from_y = if (size.h <= scr.h) @min(in, scr.h - size.h) else in;
        var best: Rect = Rect.init(from_x, from_y, size.w, size.h);
        var least: u64 = std.math.maxInt(u64);
        var y = best.y;
        while (y == from_y or y + size.h <= scr.h) : (y += 48 * s) {
            var x: i32 = from_x;
            while (x == from_x or x + size.w <= scr.w) : (x += 48 * s) {
                const at = Rect.init(x, y, size.w, size.h);
                var covered: u64 = 0;
                for (c.stack.items) |o| {
                    if (o != w and o.shown() and o.dock == null) covered += at.intersect(c.outer(o)).area();
                }
                if (covered >= least) continue;
                least = covered;
                best = at;
            }
        }
        w.x = best.x + m.border;
        w.y = best.y + m.border + m.title;
        w.placed = true;
        if (size.w > scr.w or size.h > scr.h) {
            // It cannot know how large the display is: it is told to be no larger, as far as it can be smaller. Its
            // right end is on the display in any case, for there are the title's buttons.
            const least_size = 64 * @as(u32, c.opts.theme.scale);
            const fits_w = limit(@min(w.w, scr.w - 2 * m.border), w.min.width, w.max.width, least_size);
            const fits_h = limit(@min(w.h, scr.h - 2 * m.border - m.title), w.min.height, w.max.height, least_size);
            w.want = .{ .w = fits_w, .h = fits_h };
            w.x = @min(w.x, scr.w - m.border - @as(i32, @intCast(fits_w)));
            w.y = @min(w.y, scr.h - m.border - @as(i32, @intCast(fits_h)));
        }
        c.keepReachable(w);
    }

    /// The title bar stays on the output, clear of the panel, with room to grab it.
    fn keepReachable(c: *Compositor, w: *Window) void {
        const scr = c.workArea();
        const grip = 48 * @as(i32, c.opts.theme.scale);
        const m = c.chrome.metrics;
        const top = m.title + m.border;
        w.x = std.math.clamp(w.x, @min(0, grip - @as(i32, @intCast(w.w))), @max(0, scr.w - grip));
        w.y = std.math.clamp(w.y, top, @max(top, scr.h));
    }

    /// Where the stack ends for every window but the docked one.
    fn stackTop(c: *const Compositor) usize {
        return c.stack.items.len - @intFromBool(c.dock != null);
    }

    /// The highest window with something to show, but for `not` and the panel's.
    fn topmost(c: *const Compositor, not: ?*const Window) ?*Window {
        var i = c.stack.items.len;
        while (i > 0) {
            i -= 1;
            const o = c.stack.items[i];
            if (o != not and o.shown() and o.dock == null and !o.client.doomed) return o;
        }
        return null;
    }

    /// A window appeared, for the first time or again: it takes neither the focus nor the top from
    /// anybody but its own client, so a program in the background cannot cover the one in use. The
    /// exception is the program the user just started from the panel or from the window in use.
    fn focusNew(c: *Compositor, w: *Window, now: u64) void {
        defer w.client.seen = true;
        if (!c.launched(w, now)) if (c.holder(w)) |f| if (f.client != w.client) return c.putUnder(w, f);
        c.raise(w);
        if (!c.panelHasKeys()) c.setFocus(w);
    }

    /// Whether this window's client was started for the user and may take the keyboard; true once.
    fn launched(c: *Compositor, w: *const Window, now: u64) bool {
        const cl = w.client;
        const l = c.launch orelse return false;
        if (now > l.until) c.launch = null;
        if (now > l.until or cl.pid != l.pid) return false;
        if (l.by) |by| {
            // The number may be another process's by now: a child is what the kernel says is one.
            if (cl.parent != by.pid or cl.seen) return false;
            // It passes on the keyboard, so it must still have it.
            const f = c.holder(w) orelse return false;
            if (f.client != by) return false;
        }
        c.launch = null;
        return true;
    }

    /// The user pressed something: what was still to come of the last choice in the panel would
    /// now be in the way.
    fn notePress(c: *Compositor) void {
        c.pressed_at = c.nextSerial();
        c.launch = null;
        c.menu_key = false;
    }

    fn putUnder(c: *Compositor, w: *Window, f: *Window) void {
        const from = std.mem.indexOfScalar(*Window, c.stack.items, w).?;
        const to = std.mem.indexOfScalar(*Window, c.stack.items, f).?;
        if (from < to) return;
        std.mem.rotate(*Window, c.stack.items[to .. from + 1], from - to);
        c.pointer_stale = true;
    }

    fn panelHasKeys(c: *const Compositor) bool {
        return if (c.focused) |f| f.dock != null else false;
    }

    /// The window, but for `not`, that has the keyboard, or gets it back when the panel's menu
    /// closes: the topmost, for whatever takes the keyboard is raised, and what appears is put
    /// under it.
    fn holder(c: *const Compositor, not: ?*const Window) ?*Window {
        return if (c.panelHasKeys()) c.topmost(not) else c.focused;
    }

    fn raise(c: *Compositor, w: *Window) void {
        const i = std.mem.indexOfScalar(*Window, c.stack.items, w).?;
        if (i + 1 >= c.stackTop()) return;
        std.mem.rotate(*Window, c.stack.items[i..c.stackTop()], 1);
        if (w.shown()) c.addDamage(c.outer(w));
        c.pointer_stale = true;
    }

    // ---- arranging --------------------------------------------------------------------

    /// To the top, with the keyboard, and on the screen again if it was minimised.
    fn bring(c: *Compositor, w: *Window) void {
        w.hidden = false;
        c.raise(w);
        c.setFocus(w);
        // It may be on top already, and the pointer over it.
        c.pointer_stale = true;
    }

    /// Off the screen, and below those that are on it: for Alt+Tab it comes after them, and before what was
    /// minimised earlier.
    fn minimise(c: *Compositor, w: *Window) void {
        if (w.hidden or !w.mapped() or w.dock != null or c.opts.kiosk) return;
        c.addDamage(c.outer(w));
        w.hidden = true;
        c.lose(w);
        const i = std.mem.indexOfScalar(*Window, c.stack.items, w).?;
        var to: usize = 0;
        while (to < i and c.stack.items[to].hidden) to += 1;
        std.mem.rotate(*Window, c.stack.items[to .. i + 1], i - to);
    }

    fn setTile(c: *Compositor, w: *Window, to: arrange.Tile) void {
        if (w.tile == to or !w.mapped() or w.dock != null or c.opts.kiosk) return;
        if (w.tile == .none) w.back = w.settled();
        w.tile = to;
        c.damageTitle(w);
        c.retile(w);
    }

    /// Ask for the size its tile has now, or for the one it had before.
    fn retile(c: *Compositor, w: *Window) void {
        const m = c.chrome.metrics;
        const r = if (w.tile == .none) w.back orelse return else blk: {
            const o = arrange.part(c.workArea(), w.tile);
            break :blk Rect.init(o.x + m.border, o.y + m.border + m.title, o.w - 2 * m.border, o.h - 2 * m.border - m.title);
        };
        const least = 64 * @as(u32, c.opts.theme.scale);
        w.want = .{ .w = limit(r.w, w.min.width, w.max.width, least), .h = limit(r.h, w.min.height, w.max.height, least), .to = .{ .x = r.x, .y = r.y } };
        if (w.tile != .none) {
            // With limits of its own it is narrower, or wider: then the title's buttons can still be reached.
            const n = &w.want.?;
            const spare = r.w - @as(i32, @intCast(n.w));
            const x = switch (w.tile) {
                .none, .left => r.x,
                .right => r.x + spare,
                .full => r.x + @divTrunc(spare, 2),
            };
            n.to.?.x = @min(x, @as(i32, @intCast(c.workArea().right())) - m.border - @as(i32, @intCast(n.w)));
        }
        c.pushWant(w);
    }

    fn moveTo(c: *Compositor, w: *Window, to: Point) void {
        if (w.shown()) c.addDamage(c.outer(w));
        w.x = to.x;
        w.y = to.y;
        if (w.tile == .none) c.keepReachable(w);
        if (w.shown()) c.addDamage(c.outer(w));
        c.pointer_stale = true;
    }

    /// It stays with the pointer, whenever a size that it was asked for comes.
    fn forgetPlace(w: *Window) void {
        if (w.want) |*n| n.to = null;
        if (w.sent) |*n| n.to = null;
        if (w.acked) |*n| n.to = null;
    }

    fn dragMove(c: *Compositor, x: i32, y: i32) void {
        const g = &c.grab.move;
        const w = g.win;
        const far = 6 * @as(i32, c.opts.theme.scale);
        if (!g.moving and @abs(x - g.px) < far and @abs(y - g.py) < far) return;
        if (!g.moving) {
            // In its own size, with the pointer as far along the title as it was, and on it.
            const own = if (w.tile == .none) w.settled() else w.back.?;
            g.dx = @intCast(@divTrunc(@as(i64, g.dx) * own.w, @max(1, @as(i64, w.w))));
            if (g.dy >= 0) g.dy = -@divTrunc(c.chrome.metrics.title, 2);
            if (w.tile != .none) {
                w.tile = .none;
                c.retile(w);
            }
            forgetPlace(w);
        }
        g.moving = true;
        c.title_click = .{};
        c.addDamage(c.outer(w));
        w.x = x - g.dx;
        w.y = y - g.dy;
        c.keepReachable(w);
        c.addDamage(c.outer(w));
        c.setSnap(if (c.opts.kiosk) .none else arrange.atEdge(c.screen(), x, y));
    }

    /// Show where the window that is dragged will go.
    fn setSnap(c: *Compositor, to: arrange.Tile) void {
        const g = &c.grab.move;
        if (g.to == to) return;
        for ([_]arrange.Tile{ g.to, to }) |t| if (t != .none) c.addDamage(arrange.part(c.workArea(), t));
        g.to = to;
    }

    /// Whether this is the second click on the title of `w` within a short time.
    fn doubleClick(c: *Compositor, w: *const Window, now: u64) bool {
        const last = c.title_click;
        const x = c.px >> 8;
        const y = c.py >> 8;
        const near = 6 * @as(i32, c.opts.theme.scale);
        const twice = last.number == w.number and now -| last.at <= double_click_ns and @abs(x - last.x) < near and @abs(y - last.y) < near;
        c.title_click = if (twice) .{} else .{ .number = w.number, .at = now, .x = x, .y = y };
        return twice;
    }

    /// A key that is the desktop's own. True: no window gets it.
    fn shortcut(c: *Compositor, code: u16) bool {
        if (c.opts.kiosk) return false;
        // They are no window's either while a button is held.
        const busy = c.grab != .none;
        const mods = c.keys.modifiers();
        const k = keymap.key;
        if (c.switching) |*s| {
            switch (code) {
                k.tab => s.move(mods.shift),
                k.down, k.right => s.move(false),
                k.up, k.left => s.move(true),
                k.escape => return c.endSwitch(false),
                else => return true,
            }
            c.damageSwitch();
            return true;
        }
        if (code == k.tab and mods.alt and !mods.ctrl and !mods.super) return busy or c.beginSwitch(mods.shift);
        if (!mods.super or mods.ctrl or mods.alt or mods.shift) return false;
        const w = if (busy) null else c.holder(null);
        switch (code) {
            k.up => if (w) |x| c.setTile(x, .full),
            k.left => if (w) |x| c.setTile(x, .left),
            k.right => if (w) |x| c.setTile(x, .right),
            k.down => if (w) |x| if (x.tile != .none) c.setTile(x, .none) else c.minimise(x),
            else => return false,
        }
        return true;
    }

    fn beginSwitch(c: *Compositor, back: bool) bool {
        var s: arrange.Switch = .{};
        const first = c.holder(null);
        if (first) |f| s.add(f.number);
        // Those on the screen from the top, and then those that are minimised.
        for ([_]bool{ false, true }) |hidden| {
            var i = c.stack.items.len;
            while (i > 0) {
                i -= 1;
                const w = c.stack.items[i];
                if (w != first and w.mapped() and w.dock == null and w.hidden == hidden and !w.client.doomed) s.add(w.number);
            }
        }
        if (s.n == 0) return true;
        // From the one in use to the one before it.
        if (first != null or back) s.move(back);
        c.switching = s;
        c.repeat = null;
        c.damageSwitch();
        return true;
    }

    /// Alt is up: the window chosen is the one in use. Or Escape was pressed, and nothing changes.
    fn endSwitch(c: *Compositor, take: bool) bool {
        const s = c.switching orelse return true;
        c.damageSwitch();
        c.switching = null;
        if (!take) return true;
        const number = s.chosen() orelse return true;
        for (c.stack.items) |w| if (w.number == number and w.mapped()) {
            c.bring(w);
            break;
        };
        return true;
    }

    fn damageSwitch(c: *Compositor) void {
        if (c.switcherBox()) |r| c.addDamage(r);
    }

    /// Where Alt+Tab's list lies over the windows and the panel, while it does: nothing of them can be seen there,
    /// and a press there or anywhere ends the list and reaches none of them.
    pub fn switcherBox(c: *const Compositor) ?Rect {
        const s = c.switching orelse return null;
        return c.chrome.switchBox(c.workArea(), s.n);
    }

    fn setToolHover(c: *Compositor, w: ?*Window, tool: chrome_mod.Tool) void {
        if (c.tool_hover) |h| {
            if (w == h.win and tool == h.tool) return;
            c.damageTitle(h.win);
        }
        c.tool_hover = if (w) |n| .{ .win = n, .tool = tool } else null;
        if (w) |n| c.damageTitle(n);
    }

    fn overTool(c: *const Compositor, w: *const Window, tool: chrome_mod.Tool) bool {
        const hit = c.hitTest() orelse return false;
        return hit.win == w and hit.part == .tool and hit.part.tool == tool;
    }

    /// The window shows nothing now: it holds no focus, pointer or grab.
    fn lose(c: *Compositor, w: *Window) void {
        switch (c.grab) {
            .none => {},
            .client => |g| if (g == w) {
                c.grab = .none;
            },
            .move => |g| if (g.win == w) {
                c.setSnap(.none);
                c.grab = .none;
            },
            .resize => |g| if (g.win == w) {
                c.grab = .none;
            },
            .close => |g| if (g.win == w) {
                c.grab = .none;
            },
            .tool => |g| if (g.win == w) {
                c.grab = .none;
            },
        }
        if (c.close_hover == w) c.close_hover = null;
        if (c.tool_hover) |h| if (h.win == w) {
            c.tool_hover = null;
        };
        c.damageSwitch();
        if (c.switching) |*s| s.remove(w.number);
        c.damageSwitch();
        if (c.hover == w) c.setHover(null);
        if (c.focused == w) c.setFocus(c.topmost(w));
        c.pointer_stale = true;
    }

    fn destroyWindow(c: *Compositor, w: *Window) void {
        if (w.shown()) c.addDamage(c.outer(w));
        // Out of the client's table first: events for it would name a dead object.
        _ = w.client.windows.remove(w.id);
        if (c.hover == w) c.dropHover();
        const focused = c.focused == w;
        if (focused) c.endKeys();
        c.unlist(w);
        c.lose(w);
        if (c.dock == w) {
            c.dock = null;
            c.areaChanged();
        }
        _ = c.stack.orderedRemove(std.mem.indexOfScalar(*Window, c.stack.items, w).?);
        if (w.current) |b| c.unuse(b);
        if (w.pending) |b| c.unuse(b);
        c.allocator.destroy(w);
    }

    fn damageTitle(c: *Compositor, w: *const Window) void {
        if (w.shown() and w.dock == null) c.addDamage(c.chrome.titleBar(w.content()));
    }

    // ---- the panel's list ---------------------------------------------------------------

    fn listDue(w: *const Window, f: ?*const Window) bool {
        if (!w.mapped() or w.dock != null) return false;
        return !w.listed or w.title_due or w.told_focused != (w == f) or w.told_hidden != w.hidden;
    }

    fn unlist(c: *Compositor, w: *Window) void {
        if (!w.listed) return;
        w.listed = false;
        c.listed -= 1;
        // Untold it would keep a button for a window that is not there.
        c.gone.append(c.allocator, w.number) catch if (c.panel) |cl| fail(cl, .no_resources);
    }

    /// The panel can be told something: it has said hello, and has read what came before.
    fn panelReady(c: *const Compositor) ?*Client {
        const cl = c.panel orelse return null;
        return if (cl.doomed or cl.session.version < p.eventSince(.panel_window) or cl.out.items.len > 0) null else cl;
    }

    fn anyListDue(c: *const Compositor) bool {
        if (c.gone.items.len > 0) return true;
        const f = c.holder(null);
        for (c.stack.items) |w| if (listDue(w, f)) return true;
        return false;
    }

    /// Tell the panel what changed, a batch at a time. A title that changed twice in between
    /// is told once.
    fn listTick(c: *Compositor, now: u64) void {
        const cl = c.panelReady() orelse return;
        if (now < c.next_list_at or !c.anyListDue()) return;
        c.next_list_at = now + c.opts.list_interval_ns;
        var n: usize = 0;
        while (n < list_batch and c.gone.items.len > 0) : (n += 1) {
            c.send(cl, 0, .{ .panel_window_gone = .{ .window = c.gone.orderedRemove(0) } });
        }
        const f = c.holder(null);
        for (c.stack.items) |w| {
            if (n >= list_batch) return;
            if (!listDue(w, f)) continue;
            const whole = cl.session.version >= p.eventSince(.panel_program);
            if (!w.listed) {
                w.listed = true;
                c.listed += 1;
                if (whole) {
                    c.send(cl, 0, .{ .panel_program = .{ .window = w.number, .name = w.client.name_buf[0..w.client.name_len] } });
                    n += 1;
                }
            }
            w.title_due = false;
            w.told_focused = w == f;
            w.told_hidden = w.hidden;
            c.send(cl, 0, .{ .panel_window = .{ .window = w.number, .flags = .{ .focused = w.told_focused, .minimised = w.hidden and whole }, .title = w.title() } });
            n += 1;
        }
    }

    // ---- closing ----------------------------------------------------------------------

    /// The user clicked the close button. The client is asked, and may save, ask or refuse;
    /// one already known not to answer is ended.
    fn closeClicked(c: *Compositor, w: *Window, now: u64) void {
        if (w.unresponsive) return fail(w.client, .closed_by_user);
        if (w.client.session.version < p.eventSince(.close)) {
            w.unresponsive = true;
            return c.damageTitle(w);
        }
        c.askToClose(w, now);
    }

    fn askToClose(c: *Compositor, w: *Window, now: u64) void {
        // One question at a time: more clicks do not queue more.
        if (w.close_serial != 0) return;
        w.close_serial = c.nextSerial();
        w.close_at = now;
        c.send(w.client, w.id, .{ .close = .{ .serial = w.close_serial } });
    }

    /// Questions gone unanswered, and a close button held down.
    fn closeTick(c: *Compositor, now: u64) void {
        for (c.stack.items) |w| {
            if (w.close_serial == 0 or w.unresponsive or now -| w.close_at < c.opts.close_answer_ns) continue;
            w.unresponsive = true;
            c.damageTitle(w);
        }
        if (c.grab == .close) {
            const g = &c.grab.close;
            const since = g.since orelse return;
            if (now -| since >= c.opts.hold_end_ns) return fail(g.win.client, .closed_by_user);
            if (!g.warned and now -| since >= c.opts.hold_warn_ns) {
                g.warned = true;
                c.damageTitle(g.win);
            }
        }
    }

    /// The window that is being asked, by its number; 0: none yet.
    const Leaving = struct {
        window: u32 = 0,
        since: u64,
        state: enum { asked, asking, silent } = .asked,
        /// What it answered, until that is acted on.
        said: ?p.CloseAnswer = null,
        /// The panel was told that it is silent.
        named: bool = false,
    };

    fn listedWindow(c: *const Compositor, number: u32) ?*Window {
        for (c.stack.items) |w| if (w.number == number and w.dock == null and w.mapped() and !w.client.doomed) return w;
        return null;
    }

    fn tellLeaving(c: *Compositor, number: u32, state: p.ClosingState) void {
        const cl = c.panel orelse return;
        if (cl.session.version >= p.eventSince(.panel_closing)) c.send(cl, 0, .{ .panel_closing = .{ .window = number, .state = state } });
    }

    /// Ask no further window.
    fn stay(c: *Compositor, number: u32) void {
        if (c.leaving == null) return;
        c.leaving = null;
        c.tellLeaving(number, .kept);
    }

    /// The window that is being asked has a question.
    fn asks(c: *Compositor, w: *Window, now: u64) void {
        const l = &c.leaving.?;
        if (l.state == .asking) return;
        l.state = .asking;
        l.since = now;
        c.launch = null;
        c.bring(w);
        c.tellLeaving(w.number, .asking);
    }

    fn silent(c: *Compositor) void {
        const l = &c.leaving.?;
        l.state = .silent;
        l.named = true;
        c.tellLeaving(l.window, .silent);
    }

    /// Ask one window after another, the front one first: where the user keeps one, those behind it were not asked.
    fn leaveTick(c: *Compositor, now: u64) void {
        const l = if (c.leaving) |*l| l else return;
        if (c.listedWindow(l.window)) |w| {
            // While the user answers the panel, no window takes the keyboard for what it says, nor ends the question.
            if (l.said) |said| if (!c.panelHasKeys()) {
                l.said = null;
                if (said == .kept) return c.stay(w.number);
                c.asks(w, now);
            };
            const old = w.client.session.version < p.requestSince(.close_state);
            switch (l.state) {
                .asked => if (w.unresponsive) c.silent() else if (w.close_serial != 0) {} else if (old and now -| l.since >= c.opts.close_old_ns) c.asks(w, now) else if (now -| l.since >= c.opts.close_busy_ns) c.silent(),
                .asking => if (now -| l.since >= c.opts.close_asking_ns) c.stay(w.number),
                .silent => {},
            }
            return;
        }
        var i = c.stack.items.len;
        const next = while (i > 0) {
            i -= 1;
            if (c.listedWindow(c.stack.items[i].number)) |w| break w;
        } else {
            c.leaving = null;
            return c.tellLeaving(0, .closed);
        };
        l.* = .{ .window = next.number, .since = now };
        if (next.client.session.version < p.eventSince(.close)) next.unresponsive = true;
        // It is not ended for that alone, as by the button: the user is asked.
        if (next.unresponsive) {
            c.damageTitle(next);
            return c.silent();
        }
        c.askToClose(next, now);
    }

    pub fn leaveDue(c: *const Compositor) ?u64 {
        const l = c.leaving orelse return null;
        const w = c.listedWindow(l.window) orelse return 0;
        if (l.said != null and !c.panelHasKeys()) return 0;
        return switch (l.state) {
            .asked => if (w.close_serial != 0) null else l.since + if (w.client.session.version < p.requestSince(.close_state)) c.opts.close_old_ns else c.opts.close_busy_ns,
            .asking => l.since + c.opts.close_asking_ns,
            .silent => null,
        };
    }

    fn setCloseHover(c: *Compositor, w: ?*Window) void {
        if (c.close_hover == w) return;
        if (c.close_hover) |o| c.damageTitle(o);
        c.close_hover = w;
        if (w) |n| c.damageTitle(n);
    }

    fn overClose(c: *const Compositor, w: *const Window) bool {
        const hit = c.hitTest() orelse return false;
        return hit.win == w and hit.part == .close;
    }

    // ---- focus ------------------------------------------------------------------------

    /// Forget what the focused window was told: focus_out says every key is up.
    fn endKeys(c: *Compositor) void {
        c.keys_told = .{};
        c.repeat = null;
    }

    fn alive(w: *const Window) bool {
        return w.client.windows.get(w.id) == w;
    }

    fn setFocus(c: *Compositor, w: ?*Window) void {
        if (c.focused == w) return;
        const old_client = if (c.focused) |o| o.client else null;
        if (c.focused) |o| {
            if (alive(o) and !c.paused) c.send(o.client, o.id, .focus_out);
            if (o.shown()) c.addDamage(c.outer(o));
        }
        c.endKeys();
        c.focused = w;
        if (w) |n| {
            if (!c.paused) {
                c.send(n.client, n.id, .focus_in);
                if (n.client != old_client) c.sendSelection(n.client);
            }
            c.addDamage(c.outer(n));
        }
    }

    // ---- clipboard --------------------------------------------------------------------

    /// Tell the focused client what is on offer. No other client learns of it.
    fn sendSelection(c: *Compositor, cl: *Client) void {
        var list: [p.max_mime_types][]const u8 = undefined;
        for (0..c.clip_n) |i| list[i] = c.clip_mimes[i][0..c.clip_lens[i]];
        c.send(cl, 0, .{ .selection = .{ .mime_types = list[0..c.clip_n] } });
    }

    fn clearClipboard(c: *Compositor) void {
        c.clip_owner = null;
        c.clip_n = 0;
        if (!c.paused) if (c.focused) |f| c.sendSelection(f.client);
    }

    // ---- input ------------------------------------------------------------------------

    pub fn input(c: *Compositor, ev: input_mod.Event, now: u64) void {
        if (c.paused) return;
        defer c.sweep();
        if (ev == .key and ev.key.pressed) if (c.mark) |*m| m.dismiss(now);
        const s = c.screen();
        switch (ev) {
            .motion_abs => |m| c.movePointer(@intCast(@as(u64, m.x) * @as(u32, @intCast(s.w)) >> 8), @intCast(@as(u64, m.y) * @as(u32, @intCast(s.h)) >> 8), now),
            .motion_rel => |m| c.movePointer(c.px +| m.dx *| 256, c.py +| m.dy *| 256, now),
            .wheel => |m| if (c.grab == .none or c.grab == .client) if (c.hover) |h| {
                // Up is towards the start of the content: a negative distance.
                const click = 15 * 256 * @as(i32, c.opts.theme.scale);
                if (m.vertical != 0) c.send(h.client, h.id, .{ .pointer_axis = .{ .axis = .vertical, .value = 0 -| m.vertical *| click } });
                if (m.horizontal != 0) c.send(h.client, h.id, .{ .pointer_axis = .{ .axis = .horizontal, .value = m.horizontal *| click } });
            },
            .key => |k| if (k.code < input_mod.key_count and c.ignored.isSet(k.code)) {
                c.ignored.set(k.code, k.pressed);
            } else if (keymap.isButton(k.code)) c.button(k.code, k.pressed, now) else c.keyChange(k.code, k.pressed, now),
        }
    }

    fn keyChange(c: *Compositor, code: u16, pressed: bool, now: u64) void {
        if (code >= input_mod.key_count or c.keys_down.isSet(code) == pressed) return;
        c.keys_down.set(code, pressed);
        c.keys.update(code, pressed);
        if (!pressed) if (c.repeat) |r| if (r.code == code) {
            c.repeat = null;
        };
        // Before the release is sent: Alt pressed and let go alone opens the menu bar of many programs. The
        // one that loses the keyboard here has focus_out for it.
        if (!pressed and c.switching != null and !c.keys.modifiers().alt) _ = c.endSwitch(true);
        if (pressed) c.notePress();
        if (pressed and c.shortcut(code)) return;
        if (keymap.State.isMenuKey(code)) if (c.menuPanel()) |cl| {
            if (pressed) {
                c.menu_key = c.buttons.count() == 0;
            } else if (c.menu_key) {
                c.menu_key = false;
                const serial = c.nextSerial();
                remember(cl, serial, now);
                c.send(cl, 0, .{ .panel_menu = .{ .serial = serial } });
            }
            return;
        };
        const f = c.focused orelse return;
        if (!pressed and !c.keys_told.isSet(code)) return;
        c.keys_told.set(code, pressed);
        c.sendKey(f, code, if (pressed) .pressed else .released, now);
        if (pressed and keymap.isPaste(code, c.keys.modifiers())) c.paste = c.serial;
        if (pressed and !keymap.State.isModifier(code)) c.repeat = .{ .code = code, .at = now + c.opts.repeat_delay_ns };
    }

    /// The panel, if it can be asked for its menu. The menu's key is then no window's; held with
    /// another key it is a modifier like the others.
    fn menuPanel(c: *const Compositor) ?*Client {
        const cl = c.panel orelse return null;
        return if (cl.doomed or c.dock == null or cl.session.version < p.eventSince(.panel_menu)) null else cl;
    }

    fn sendKey(c: *Compositor, w: *Window, code: u16, state: p.KeyState, now: u64) void {
        const mods = c.keys.modifiers();
        const r = keymap.resolveIn(c.opts.layout, code, state, c.keys);
        const serial = c.nextSerial();
        remember(w.client, serial, now);
        c.send(w.client, w.id, .{ .key = .{
            .serial = serial,
            .keycode = code,
            .state = state,
            .keysym = r.keysym,
            .modifiers = mods,
            .utf8 = if (state == .released) "" else r.text(),
        } });
    }

    fn movePointer(c: *Compositor, x: i32, y: i32, now: u64) void {
        const s = c.screen();
        const nx = std.math.clamp(x, 0, s.w * 256 - 1);
        const ny = std.math.clamp(y, 0, s.h * 256 - 1);
        if (nx == c.px and ny == c.py) return;
        c.px = nx;
        c.py = ny;
        c.cursor_move_due = true;
        const ix = nx >> 8;
        const iy = ny >> 8;
        switch (c.grab) {
            .move => c.dragMove(ix, iy),
            .resize => c.dragResize(true),
            .close => |*g| {
                const over = c.overClose(g.win);
                if (over == (g.since != null)) return;
                g.since = if (over) now else null;
                g.warned = false;
                c.damageTitle(g.win);
            },
            .tool => |*g| {
                const over = c.overTool(g.win, g.tool);
                if (over == g.over) return;
                g.over = over;
                c.damageTitle(g.win);
            },
            .client, .none => c.repick(),
        }
    }

    fn localX(c: *const Compositor, w: *const Window) i32 {
        return c.px -| w.x *| 256;
    }
    fn localY(c: *const Compositor, w: *const Window) i32 {
        return c.py -| w.y *| 256;
    }

    fn sendMotion(c: *Compositor, w: *Window) void {
        c.told = .{ .x = c.localX(w), .y = c.localY(w) };
        c.send(w.client, w.id, .{ .pointer_motion = .{ .x = c.told.x, .y = c.told.y } });
    }

    /// The pointer moved in the window, or the window under it.
    fn follow(c: *Compositor, w: *Window) void {
        if (c.told.x != c.localX(w) or c.told.y != c.localY(w)) c.sendMotion(w);
    }

    fn dragResize(c: *Compositor, resizing: bool) void {
        const g = c.grab.resize;
        const w = g.win;
        const dx = (c.px >> 8) - g.px;
        const dy = (c.py >> 8) - g.py;
        if (dx != 0 or dy != 0) {
            // A size of its own from here on.
            w.tile = .none;
            forgetPlace(w);
        } else if (!w.told_resizing and (if (w.want) |n| !n.resizing else true)) {
            // Only touched: a size that is on its way to it still holds.
            return;
        }
        var nw: i64 = g.w;
        var nh: i64 = g.h;
        if (g.edges.right) nw += dx;
        if (g.edges.left) nw -= dx;
        if (g.edges.bottom) nh += dy;
        if (g.edges.top) nh -= dy;
        const least = 64 * @as(u32, c.opts.theme.scale);
        w.want = .{
            .w = limit(nw, w.min.width, w.max.width, least),
            .h = limit(nh, w.min.height, w.max.height, least),
            .keep_right = g.edges.left,
            .keep_bottom = g.edges.top,
            .resizing = resizing,
        };
        c.pushWant(w);
    }

    /// `v` within the client's limits (0: none), the compositor's own least size, and what a
    /// buffer can be.
    fn limit(v: i64, min: u32, max: u32, least: u32) u32 {
        const lo = @max(min, least);
        const hi = @max(lo, if (max == 0) p.max_dimension else max);
        return @intCast(std.math.clamp(v, lo, @min(hi, p.max_dimension)));
    }

    const Hit = struct { win: *Window, part: union(enum) { content, title, close, tool: chrome_mod.Tool, edge: Edges } };

    fn hitTest(c: *const Compositor) ?Hit {
        const x = c.px >> 8;
        const y = c.py >> 8;
        var i = c.stack.items.len;
        while (i > 0) {
            i -= 1;
            const w = c.stack.items[i];
            if (!w.shown()) continue;
            const r = w.content();
            if (w.seen().contains(x, y) or w.risen()) return .{ .win = w, .part = .content };
            if (w.dock != null) continue;
            const m = c.chrome.metrics;
            const o = c.chrome.outer(r);
            if (!o.inset(-m.grip).contains(x, y)) continue;
            // Near a corner both edges move.
            const near = m.corner;
            var e: Edges = .{
                .left = x < r.x,
                .right = x >= r.right(),
                .top = y < o.y + m.border,
                .bottom = y >= r.bottom(),
            };
            // Along the edge of the screen there is nothing to pull at.
            switch (w.tile) {
                .none => {},
                .full => e = .{},
                .left => e = .{ .right = e.right },
                .right => e = .{ .left = e.left },
            }
            if (!e.any()) {
                const bar = c.chrome.titleBar(r);
                // The border belongs to what is beside it: the corner of the screen closes.
                const bx = std.math.clamp(x, bar.x, bar.x + bar.w - 1);
                const by = @max(y, bar.y);
                if (c.chrome.closeButton(r).contains(bx, by)) return .{ .win = w, .part = .close };
                for ([_]chrome_mod.Tool{ .minimise, .maximise }) |t| if (c.chrome.toolButton(r, t).contains(bx, by)) return .{ .win = w, .part = .{ .tool = t } };
                return .{ .win = w, .part = .title };
            }
            if (w.tile != .none) return .{ .win = w, .part = .{ .edge = e } };
            if (e.left or e.right) {
                if (y < o.y + near) e.top = true;
                if (y >= o.bottom() - near) e.bottom = true;
            }
            if (e.top or e.bottom) {
                if (x < o.x + near) e.left = true;
                if (x >= o.right() - near) e.right = true;
            }
            return .{ .win = w, .part = .{ .edge = e } };
        }
        return null;
    }

    fn button(c: *Compositor, code: u16, pressed: bool, now: u64) void {
        if (code >= input_mod.key_count or c.buttons.isSet(code) == pressed) return;
        const first = c.buttons.count() == 0;
        c.buttons.set(code, pressed);
        if (pressed) {
            c.notePress();
            // The list lies over what is there: the press is for neither.
            if (c.switching != null) {
                _ = c.endSwitch(false);
                return;
            }
        }
        if (pressed and first and c.grab == .none) {
            const hit = c.hitTest() orelse return;
            const w = hit.win;
            // A click on the panel leaves the keyboard where it is.
            if (w.dock == null) {
                c.raise(w);
                c.setFocus(w);
            }
            switch (hit.part) {
                .content => {
                    c.setHover(w);
                    c.grab = .{ .client = w };
                },
                .title => if (code == input_mod.btn_left) {
                    if (c.doubleClick(w, now)) return c.setTile(w, if (w.tile == .full) .none else .full);
                    c.grab = .{ .move = .{ .win = w, .dx = (c.px >> 8) - w.x, .dy = (c.py >> 8) - w.y, .px = c.px >> 8, .py = c.py >> 8, .from = if (w.tile == .none) w.settled() else w.back.? } };
                },
                .close => if (code == input_mod.btn_left) {
                    c.grab = .{ .close = .{ .win = w, .since = now } };
                    c.damageTitle(w);
                },
                .tool => |t| if (code == input_mod.btn_left) {
                    c.grab = .{ .tool = .{ .win = w, .tool = t } };
                    c.damageTitle(w);
                },
                .edge => |e| if (code == input_mod.btn_left) {
                    c.grab = .{ .resize = .{ .win = w, .edges = e, .px = c.px >> 8, .py = c.py >> 8, .w = w.w, .h = w.h } };
                },
            }
        }
        switch (c.grab) {
            .client => |w| {
                const serial = c.nextSerial();
                remember(w.client, serial, now);
                c.send(w.client, w.id, .{ .pointer_button = .{ .serial = serial, .button = code, .state = if (pressed) .pressed else .released } });
            },
            .resize => if (c.buttons.count() == 0) c.dragResize(false),
            .close => |g| if (c.buttons.count() == 0) {
                c.damageTitle(g.win);
                // A click is a press and a release on the button.
                if (g.since != null) c.closeClicked(g.win, now);
            },
            .tool => |g| if (c.buttons.count() == 0) {
                c.damageTitle(g.win);
                c.grab = .none;
                c.pointer_stale = true;
                if (g.over) switch (g.tool) {
                    .minimise => c.minimise(g.win),
                    .maximise => c.setTile(g.win, if (g.win.tile == .full) .none else .full),
                };
            },
            .move => |g| if (c.buttons.count() == 0 and g.to != .none) {
                c.setSnap(.none);
                c.setTile(g.win, g.to);
                g.win.back = g.from;
            },
            else => {},
        }
        if (c.buttons.count() == 0 and c.grab != .none) {
            c.grab = .none;
            c.pointer_stale = true;
        }
    }

    /// Find the window under the pointer again, unless one holds it.
    fn repick(c: *Compositor) void {
        if (c.paused) return;
        c.pointer_stale = false;
        if (c.grab == .client) c.follow(c.grab.client);
        if (c.grab != .none) return;
        const hit = c.hitTest();
        c.setHover(if (hit) |h| (if (h.part == .content) h.win else null) else null);
        c.setCloseHover(if (hit) |h| (if (h.part == .close) h.win else null) else null);
        const tool = if (hit) |h| (if (h.part == .tool) h.part.tool else null) else null;
        c.setToolHover(if (tool != null) hit.?.win else null, tool orelse .minimise);
        if (c.hover) |h| c.follow(h);
    }

    fn setHover(c: *Compositor, w: ?*Window) void {
        if (c.hover == w) return;
        if (c.hover) |o| c.send(o.client, o.id, .{ .pointer_leave = .{ .serial = c.nextSerial() } });
        c.dropHover();
        c.hover = w;
        const n = w orelse return;
        c.told = .{ .x = c.localX(n), .y = c.localY(n) };
        c.send(n.client, n.id, .{ .pointer_enter = .{ .serial = c.nextSerial(), .x = c.told.x, .y = c.told.y } });
    }

    /// The pointer left a window: its cursor goes with it.
    fn dropHover(c: *Compositor) void {
        c.hover = null;
        if (!c.cursor_custom) return;
        c.cursor_image = backend_mod.arrow(c.opts.theme.scale);
        c.cursor_custom = false;
        c.cursor_hidden = false;
        c.cursor_set_due = true;
    }

    // ---- frames -----------------------------------------------------------------------

    fn addDamage(c: *Compositor, r: Rect) void {
        c.damage.add(r.intersect(c.screen()));
    }

    /// The last presented frame is on screen, at `at` (CLOCK_MONOTONIC).
    pub fn flipDone(c: *Compositor, at: u64) void {
        defer c.sweep();
        if (c.flip_at == null) return;
        c.flip_at = null;
        for (c.stack.items) |w| if (w.frame_flying) {
            w.frame_flying = false;
            c.send(w.client, w.id, .{ .frame_done = .{ .timestamp_ns = at } });
        };
    }

    pub fn flipPending(c: *const Compositor) bool {
        return c.flip_at != null;
    }

    /// The backend's size changed (its buffers are new).
    pub fn outputResized(c: *Compositor) void {
        defer c.sweep();
        c.history.reset();
        c.damage.clear();
        c.damage.add(c.screen());
        const s = c.screen();
        c.chrome.prepare(@intCast(s.w), @intCast(s.h));
        c.placeMark();
        c.px = @min(c.px, s.w * 256 - 1);
        c.py = @min(c.py, s.h * 256 - 1);
        c.cursor_move_due = true;
        for (c.stack.items) |w| if (w.placed) {
            if (w.dock != null) {
                w.y = s.h - @as(i32, @intCast(w.h));
                c.wantDock(w);
                c.pushWant(w);
            } else if (c.opts.kiosk) c.place(w) else if (w.tile != .none) c.retile(w) else c.keepReachable(w);
        };
        c.pointer_stale = true;
    }

    fn waitsForWindow(c: *const Compositor) bool {
        if (!c.unseen) return false;
        for (c.stack.items) |w| if (w.shown()) return false;
        return true;
    }

    fn anyDue(c: *const Compositor) bool {
        for (c.stack.items) |w| if (w.frame_due) return true;
        return false;
    }

    /// When `tick` has something to do if nothing else happens first; null: never.
    pub fn deadline(c: *const Compositor) ?u64 {
        var at: ?u64 = null;
        const work = !c.paused and (!c.damage.isEmpty() or c.anyDue());
        if (work) at = if (c.flip_at) |f| f + flip_timeout_ns else if (c.waitsForWindow()) @max(c.next_frame_at, if (c.unseen_since) |t| t + c.opts.first_window_ns else 0) else c.next_frame_at;
        if (!c.paused and !c.waitsForWindow()) if (c.mark) |*m| if (m.due()) |t| {
            const from = if (c.flip_at) |f| f + flip_timeout_ns else @max(t, c.next_frame_at);
            at = @min(at orelse from, from);
        };
        if (!c.paused and (c.cursor_set_due or c.cursor_move_due)) at = @min(at orelse c.next_frame_at, c.next_frame_at);
        if (c.repeat) |r| at = @min(at orelse r.at, r.at);
        if (c.panelReady() != null and c.anyListDue()) at = @min(at orelse c.next_list_at, c.next_list_at);
        for (c.stack.items) |w| if (w.close_serial != 0 and !w.unresponsive) {
            const t = w.close_at + c.opts.close_answer_ns;
            at = @min(at orelse t, t);
        };
        if (c.leaveDue()) |t| at = @min(at orelse t, t);
        if (c.grab == .close) if (c.grab.close.since) |s| {
            const t = s + if (c.grab.close.warned) c.opts.hold_end_ns else c.opts.hold_warn_ns;
            at = @min(at orelse t, t);
        };
        return at;
    }

    /// Once per wake-up, after its events: key repeat, the cursor, a frame if one is due.
    pub fn tick(c: *Compositor, now: u64) void {
        defer c.sweep();
        if (c.repeat) |*r| if (now >= r.at) {
            r.at = now + c.opts.repeat_interval_ns;
            const code = r.code;
            if (c.focused) |f| c.sendKey(f, code, .repeated, now);
        };
        c.closeTick(now);
        c.leaveTick(now);
        c.listTick(now);
        if (c.paused) return;
        if (c.cursor_move_due) c.cursor_move_due = !c.backend.moveCursor(c.px >> 8, c.py >> 8);
        if (c.cursor_set_due) c.cursor_set_due = !c.backend.setCursor(if (c.cursor_hidden) null else &c.cursor_image);
        if (c.cursor_move_due or c.cursor_set_due) c.next_frame_at = @max(c.next_frame_at, now + ms);
        if (c.flip_at) |f| {
            if (now -| f < flip_timeout_ns) return;
            c.flipDone(now);
        }
        if (now < c.next_frame_at) return;
        if (c.waitsForWindow()) {
            if (c.unseen_since == null) c.unseen_since = now;
            if (now -| c.unseen_since.? < c.opts.first_window_ns) return;
        }
        c.unseen = false;
        if (c.mark) |*m| if (m.step(now)) |r| c.addDamage(r);
        if (c.damage.isEmpty()) {
            if (!c.anyDue()) return;
            // Commits that changed nothing visible are still paced like frames.
            c.next_frame_at = now + c.opts.frame_interval_ns;
            for (c.stack.items) |w| if (w.frame_due) {
                w.frame_due = false;
                c.send(w.client, w.id, .{ .frame_done = .{ .timestamp_ns = now } });
            };
            return;
        }
        c.next_frame_at = now + c.opts.frame_interval_ns;
        const f = c.backend.acquire();
        const region = c.history.repaint(&c.damage, f.age, c.screen());
        c.paint(f.surface, &region);
        c.backend.present(&region) catch |e| switch (e) {
            // The damage is kept, so the next frame repaints it.
            error.Busy => return,
            error.Lost => {
                c.lost = true;
                return;
            },
        };
        c.history.push(&c.damage);
        c.damage.clear();
        c.flip_at = now;
        c.frames += 1;
        for (c.stack.items) |w| {
            w.frame_flying = w.frame_due;
            w.frame_due = false;
        }
    }

    // ---- painting ---------------------------------------------------------------------

    /// Repaint `region`, each part of it from the topmost window on that hides all below it there.
    pub fn paint(c: *Compositor, s: zr.Surface, region: *const Region) void {
        for (region.slice()) |r| c.paintFrom(s, r, c.stack.items.len, 0);
    }

    /// A window hides what is under it only where its content is. So that a window on its way over the
    /// screen has not all of that drawn for the sake of its frame, `r` is cut where a large part of it is
    /// hidden, and what is left of it looked at by itself. None of the windows from `top` on hides any of `r`.
    fn paintFrom(c: *Compositor, s: zr.Surface, r: Rect, top: usize, cuts: usize) void {
        if (r.isEmpty()) return;
        var i = top;
        while (i > 0) {
            i -= 1;
            const hidden = c.solid(c.stack.items[i]).intersect(r);
            if (hidden.isEmpty()) continue;
            if (!hidden.eql(r)) {
                // Small parts, and the many parts of many windows, are not worth the cutting.
                if (cuts == max_cuts or hidden.area() < least_cut) continue;
                const right = hidden.right();
                const bottom = hidden.bottom();
                c.paintFrom(s, Rect.fromEdges(r.x, r.y, r.right(), hidden.y), i, cuts + 1);
                c.paintFrom(s, Rect.fromEdges(r.x, hidden.y, hidden.x, bottom), i, cuts + 1);
                c.paintFrom(s, Rect.fromEdges(right, hidden.y, r.right(), bottom), i, cuts + 1);
                c.paintFrom(s, Rect.fromEdges(r.x, bottom, r.right(), r.bottom()), i, cuts + 1);
            }
            return c.paintStack(s, hidden, i);
        }
        c.chrome.ground(s, r);
        c.paintStack(s, r, 0);
    }

    const max_cuts = 6;
    /// Pixels.
    const least_cut = 64 * 64;

    fn paintStack(c: *Compositor, s: zr.Surface, r: Rect, from: usize) void {
        for (c.stack.items[from..]) |w| c.paintWindow(w, s, r);
        c.paintOver(s, r);
    }

    /// Where nothing under the window can be seen.
    fn solid(c: *const Compositor, w: *const Window) Rect {
        const b = w.current orelse return .empty;
        if (w.hidden or !b.is_opaque) return .empty;
        var r = w.seen();
        // Without the rows of its round corners.
        if (w.dock == null) r.h -= c.chrome.contentRadius(r, w.tile != .none);
        return r;
    }

    /// Every pixel from scratch, with no shortcut: what `paint` must agree with.
    pub fn paintReference(c: *Compositor, s: zr.Surface) void {
        c.chrome.ground(s, s.bounds());
        for (c.stack.items) |w| c.paintWindow(w, s, s.bounds());
        c.paintOver(s, s.bounds());
    }

    /// What is over all windows for a moment.
    fn paintOver(c: *Compositor, s: zr.Surface, clip: Rect) void {
        if (c.mark) |*m| m.paint(s, clip);
        if (c.grab == .move and c.grab.move.to != .none) c.chrome.preview(s, clip, arrange.part(c.workArea(), c.grab.move.to));
        const sw = &(c.switching orelse return);
        var titles: [arrange.Switch.max][]const u8 = @splat("");
        for (sw.list[0..sw.n], titles[0..sw.n]) |number, *t| for (c.stack.items) |w| if (w.number == number) {
            t.* = if (w.title_len > 0) w.title() else "Untitled";
        };
        c.chrome.switcher(s, clip, c.switcherBox().?, titles[0..sw.n], sw.at);
    }

    fn toolLook(c: *const Compositor, w: *const Window, tool: chrome_mod.Tool) chrome_mod.Look.Button {
        if (c.grab == .tool) return if (c.grab.tool.win == w and c.grab.tool.tool == tool and c.grab.tool.over) .pressed else .plain;
        const h = c.tool_hover orelse return .plain;
        return if (h.win == w and h.tool == tool) .hover else .plain;
    }

    fn paintWindow(c: *Compositor, w: *Window, s: zr.Surface, clip: Rect) void {
        const b = w.current orelse return;
        if (w.hidden) return;
        const r = w.content();
        if (c.outer(w).intersect(clip).isEmpty()) return;
        if (w.dock != null) return blitContent(s, w.x, w.y, b, clip.intersect(w.seen()), .over);
        const held = c.grab == .close and c.grab.close.win == w and c.grab.close.since != null;
        const warned = held and c.grab.close.warned;
        c.chrome.frame(s, clip, r, w.title(), .{
            .focused = c.focused == w,
            .note = if (warned) .holding else if (w.unresponsive) .unresponsive else .none,
            .button = if (warned or w.unresponsive) .danger else if (held) .pressed else if (c.close_hover == w) .hover else .plain,
            .minimise = c.toolLook(w, .minimise),
            .maximise = c.toolLook(w, .maximise),
            .full = w.tile == .full,
            .square = w.tile != .none,
            .icon = zui.icons.ofProgram(w.client.name_buf[0..w.client.name_len]),
        });
        const k = c.chrome.contentRadius(r, w.tile != .none);
        const foot = Rect.fromEdges(r.x, r.bottom() - k, r.right(), r.bottom());
        if (foot.intersect(clip).isEmpty()) return blitContent(s, w.x, w.y, b, clip, .over);
        blitContent(s, w.x, w.y, b, clip.intersect(Rect.init(r.x, r.y, r.w, r.h - k)), .over);
        blitContent(s, w.x, w.y, b, clip.intersect(foot.intersect(Rect.init(r.x + k, r.y, r.w - 2 * k, r.h))), .over);
        for ([_]i32{ r.x, r.x + r.w - k }) |x| blitCorner(s, r, b, clip.intersect(Rect.init(x, foot.y, k, k)), k);
    }
};

/// As `blitContent`, in one of the lower corners: as much of each pixel as is inside of the round one.
fn blitCorner(s: zr.Surface, r: Rect, b: *const Buffer, clip: Rect, radius: i32) void {
    const part = clip.intersect(s.bounds());
    const k: f32 = @floatFromInt(radius);
    const left: f32 = @floatFromInt(r.x);
    const right: f32 = @floatFromInt(r.right());
    const low = @as(f32, @floatFromInt(r.bottom())) - k;
    var y = part.y;
    while (y < part.bottom()) : (y += 1) {
        const to = s.row(@intCast(y));
        const from = b.surface.row(@intCast(y - r.y));
        const dy = @max(0, @as(f32, @floatFromInt(y)) + 0.5 - low);
        var x = part.x;
        while (x < part.right()) : (x += 1) {
            const at = @as(f32, @floatFromInt(x)) + 0.5;
            const dx = @max(0, left + k - at, at - (right - k));
            const cov = std.math.clamp(k - @sqrt(dx * dx + dy * dy) + 0.5, 0, 1);
            var px = from[@intCast(x - r.x)];
            if (b.is_opaque) px |= 0xff00_0000;
            const d = &to[@intCast(x)];
            d.* = zr.color.over(zr.color.scale(px, @intFromFloat(@round(cov * 255))), d.*);
        }
    }
}

/// A client's pixels onto `s`. The buffer is shared memory the client can change at any time:
/// every pixel is read once, and no value it can hold is unsafe.
fn blitContent(s: zr.Surface, x: i32, y: i32, b: *const Buffer, clip: Rect, op: zr.ops.Op) void {
    const src = b.surface;
    if (!b.is_opaque) return zr.ops.blit(.simd, s, x, y, src, src.bounds(), clip, op);
    const at = zr.ops.placement(x, y, @intCast(src.width), @intCast(src.height), clip, s.bounds()) orelse return;
    const n: usize = @intCast(at.r.w);
    var row: u32 = 0;
    while (row < at.r.h) : (row += 1) {
        const to = s.row(@as(u32, @intCast(at.r.y)) + row)[@intCast(at.r.x)..][0..n];
        const from = src.row(at.sy + row)[at.sx..][0..n];
        for (to, from) |*d, v| d.* = v | 0xff00_0000;
    }
}
