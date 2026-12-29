//! What a page's scripts know of the outside: this table and plain data. No pointer to a window,
//! a socket or a file crosses, so the page can be in another process than its host.

const std = @import("std");

pub const Host = struct {
    ctx: *anyopaque,
    /// Milliseconds of the page's own clock, which a command may move ahead. Never goes back.
    now: *const fn (ctx: *anyopaque) f64,
    /// Milliseconds since 1970 when the page's clock stood at 0.
    epoch: f64 = 0,
    /// Real time spent, in milliseconds, for the limits.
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
    /// Answers of other origins are for the page only when they say so.
    cross_origin: bool = false,
    redirect: enum { follow, @"error", manual } = .follow,
};

pub const Answer = struct {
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
};

pub const Level = enum { log, info, warn, @"error", debug };

pub const Message = union(enum) {
    ask: Request,
    /// The page no longer wants the answer to this request.
    cancel: u32,
    log: struct { level: Level, text: []const u8, line: u32 = 0 },
    /// The page's address has changed without a load.
    address: struct { url: []const u8, replace: bool },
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
    /// Back or forward to an entry the page made with `pushState`.
    go: i32,
};

/// What the page made of an input.
pub const Outcome = struct {
    /// The page called `preventDefault`, or the default action is already done.
    handled: bool = false,
    /// A link was followed: the address, valid until the next input.
    follow: ?[]const u8 = null,
};
