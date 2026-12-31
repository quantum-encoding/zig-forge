//! What a page's scripts know of the outside: this table and plain data. No pointer to a window,
//! a socket or a file crosses, so the page can be in another process than its host.

const std = @import("std");

pub const Host = struct {
    ctx: *anyopaque,
    /// Milliseconds of the page's own clock, which a command may move ahead. Never goes back.
    now: *const fn (ctx: *anyopaque) f64,
    /// Milliseconds since 1970 when the page's clock stood at 0.
    epoch: f64 = 0,
    /// Milliseconds the calling thread has kept the processor busy, for the limits: other programs
    /// that want it too take nothing from the page.
    spent: *const fn (ctx: *anyopaque) f64,
    /// Minutes local time is ahead of UTC at a time given in ms since 1970, in UTC or local time.
    zone: ?*const fn (ctx: *anyopaque, ms: f64, is_local: bool) f64 = null,
    random: *const fn (ctx: *anyopaque, out: []u8) void,
    /// What the page asks of its host. The message is the caller's and gone on return.
    post: *const fn (ctx: *anyopaque, m: Message) error{OutOfMemory}!void,
};

pub const Header = struct { name: []const u8, value: []const u8 };

pub const Kind = enum { script, fetch, image };

pub const Request = struct {
    /// Comes back with the answer.
    id: u32,
    kind: Kind,
    url: []const u8,
    method: []const u8 = "GET",
    headers: []const Header = &.{},
    body: ?[]const u8 = null,
    /// `no_cors`: an answer of another origin may be there, but not read.
    mode: enum { cors, no_cors, same_origin } = .cors,
    redirect: enum { follow, @"error", manual } = .follow,
    /// No cookies or passwords are ever sent. With `include` an answer must still name the page's
    /// origin, since a `*` in it means nothing then.
    credentials: enum { omit, same_origin, include } = .same_origin,
    /// Ask another origin before sending even what a form could send.
    ask_first: bool = false,

    pub fn copy(r: *const Request, a: std.mem.Allocator) error{OutOfMemory}!Request {
        var x = r.*;
        x.url = try a.dupe(u8, r.url);
        x.method = try a.dupe(u8, r.method);
        const h = try a.alloc(Header, r.headers.len);
        for (h, r.headers) |*to, from| to.* = .{ .name = try a.dupe(u8, from.name), .value = try a.dupe(u8, from.value) };
        x.headers = h;
        if (r.body) |b| x.body = try a.dupe(u8, b);
        return x;
    }
};

pub const Answer = struct {
    kind: enum { basic, cors, @"opaque", opaque_redirect } = .basic,
    /// 0 when there was none.
    status: u16 = 0,
    status_text: []const u8 = "",
    /// After redirects.
    url: []const u8 = "",
    redirected: bool = false,
    headers: []const Header = &.{},
    body: []const u8 = "",
    /// Why there is no answer.
    failure: []const u8 = "",

    pub fn copy(x: *const Answer, a: std.mem.Allocator) error{OutOfMemory}!Answer {
        var y = x.*;
        y.status_text = try a.dupe(u8, x.status_text);
        y.url = try a.dupe(u8, x.url);
        y.body = try a.dupe(u8, x.body);
        y.failure = try a.dupe(u8, x.failure);
        const h = try a.alloc(Header, x.headers.len);
        for (h, x.headers) |*to, from| to.* = .{ .name = try a.dupe(u8, from.name), .value = try a.dupe(u8, from.value) };
        y.headers = h;
        return y;
    }
};

pub const Level = enum { log, info, warn, @"error", debug };

pub const Message = union(enum) {
    ask: Request,
    /// The page no longer wants the answer to this request.
    cancel: u32,
    log: struct { level: Level, text: []const u8, line: u32 = 0 },
    /// The page's address has changed without a load.
    address: struct { url: []const u8, how: enum { push, replace, moved }, by: i32 = 0 },
    /// Load another page.
    navigate: struct { url: []const u8, replace: bool },
    /// Move in the window's history, beyond what the page made itself.
    go: i32,
    /// Bring this place to the top left of the window.
    scroll: struct { x: f32, y: f32 },
    /// Scripts of this page were ended.
    ended: []const u8,
};

pub const Modifiers = packed struct { shift: bool = false, ctrl: bool = false, alt: bool = false, meta: bool = false };

/// What the user does. Positions are in CSS pixels from the top left of the window.
pub const Input = union(enum) {
    move: struct { x: f32, y: f32, mods: Modifiers = .{} },
    press: struct { x: f32, y: f32, button: u8 = 0, clicks: u32 = 1, mods: Modifiers = .{} },
    release: struct { x: f32, y: f32, button: u8 = 0, clicks: u32 = 1, mods: Modifiers = .{} },
    /// `key` and `code` as in UI Events. `text` is what the key types, if anything.
    key_down: struct { key: []const u8, code: []const u8 = "", text: []const u8 = "", repeat: bool = false, mods: Modifiers = .{} },
    key_up: struct { key: []const u8, code: []const u8 = "", mods: Modifiers = .{} },
    /// Text from an input method or the clipboard, put in the focused field.
    text: []const u8,
    scroll: struct { x: f32, y: f32 },
    /// The wheel, or two fingers. The page hears of it, then the box under it scrolls, or the page.
    wheel: struct { x: f32, y: f32, dx: f32, dy: f32, mods: Modifiers = .{} },
    /// Option number so many of the focused `select`, chosen by the user.
    pick: i32,
    /// Back or forward to an entry the page made with `pushState`.
    go: i32,
};
