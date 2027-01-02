//! zwp message definitions: opcodes, payloads, and what each message carries and targets.
//!
//! Requests travel client → zcomp, events zcomp → client. The two opcode ranges do not
//! overlap, so a decoder for one direction rejects the other's opcodes as unknown.

const std = @import("std");

/// Versions this library speaks. `hello` carries the client's; zcomp answers with the
/// lower of the two in `welcome`, and refuses a client below `version_min`.
pub const version_min: u32 = 1;
/// 2 adds `close` and `ack_close`; 3 the panel's messages; 4 the panel's
/// `panel_launch` and `panel_menu`; 5 `launch`; 6 `describe`; 7 `theme`, `panel_shape`,
/// `panel_program` and the flag `minimised`; 8 `close_state` and the closing of all windows.
pub const version_max: u32 = 8;

pub const max_damage_rects = 64;
pub const max_mime_types = 16;
pub const max_mime_bytes = 127;
pub const max_title_bytes = 256;
/// `client_name` and `keymap_name`.
pub const max_name_bytes = 64;
pub const max_key_utf8_bytes = 16;
/// Largest buffer width or height, and largest min/max window size.
pub const max_dimension: u32 = 16384;

/// Damage rectangle in buffer pixels. `x + width` and `y + height` must fit an `i32`.
pub const Rect = struct { x: i32, y: i32, width: i32, height: i32 };

/// Pixel formats, as DRM fourcc codes (little-endian u32 pixels).
pub const Format = enum(u32) {
    /// 'AR24': memory order B, G, R, A; premultiplied alpha (B8G8R8A8_UNORM).
    argb8888 = 0x34325241,
    /// 'XR24': memory order B, G, R, X; the X byte is ignored (B8G8R8X8_UNORM).
    xrgb8888 = 0x34325258,
};

pub const ObjectKind = enum { connection, window, buffer };

pub const RequestOp = enum(u16) {
    hello = 0x0001,
    window_create = 0x0002,
    window_destroy = 0x0003,
    set_title = 0x0004,
    set_min_size = 0x0005,
    set_max_size = 0x0006,
    buffer_create = 0x0007,
    buffer_destroy = 0x0008,
    attach = 0x0009,
    damage = 0x000A,
    commit = 0x000B,
    ack_configure = 0x000C,
    request_raise = 0x000D,
    clipboard_offer = 0x000E,
    clipboard_request = 0x000F,
    set_cursor = 0x0010,
    ack_close = 0x0011,
    panel_dock = 0x0012,
    panel_activate = 0x0013,
    panel_launch = 0x0014,
    launch = 0x0015,
    panel_shape = 0x0016,
    close_state = 0x0017,
    panel_close_all = 0x0018,
    panel_keep = 0x0019,
    panel_end_window = 0x001A,
};

pub const EventOp = enum(u16) {
    welcome = 0x8001,
    configure = 0x8002,
    frame_done = 0x8003,
    buffer_release = 0x8004,
    focus_in = 0x8005,
    focus_out = 0x8006,
    key = 0x8007,
    pointer_enter = 0x8008,
    pointer_leave = 0x8009,
    pointer_motion = 0x800A,
    pointer_button = 0x800B,
    pointer_axis = 0x800C,
    clipboard_send = 0x800D,
    selection = 0x800E,
    protocol_error = 0x800F,
    close = 0x8010,
    panel_window = 0x8011,
    panel_window_gone = 0x8012,
    panel_menu = 0x8013,
    describe = 0x8014,
    theme = 0x8015,
    panel_program = 0x8016,
    panel_closing = 0x8017,
};

pub fn requestOp(v: u16) ?RequestOp {
    return switch (v) {
        @intFromEnum(RequestOp.hello)...@intFromEnum(RequestOp.panel_end_window) => @enumFromInt(v),
        else => null,
    };
}

pub fn eventOp(v: u16) ?EventOp {
    return switch (v) {
        @intFromEnum(EventOp.welcome)...@intFromEnum(EventOp.panel_closing) => @enumFromInt(v),
        else => null,
    };
}

/// The version a message arrived with. In a connection of a lower version it is unknown.
pub fn requestSince(op: RequestOp) u32 {
    return switch (op) {
        .ack_close => 2,
        .panel_dock, .panel_activate => 3,
        .panel_launch => 4,
        .launch => 5,
        .panel_shape => 7,
        .close_state, .panel_close_all, .panel_keep, .panel_end_window => 8,
        else => 1,
    };
}

pub fn eventSince(op: EventOp) u32 {
    return switch (op) {
        .close => 2,
        .panel_window, .panel_window_gone => 3,
        .panel_menu => 4,
        .describe => 6,
        .theme, .panel_program => 7,
        .panel_closing => 8,
        else => 1,
    };
}

/// Descriptors a request carries (SCM_RIGHTS on the same datagram).
pub fn requestFds(op: RequestOp) u16 {
    return switch (op) {
        .buffer_create, .clipboard_request => 1,
        else => 0,
    };
}

pub fn eventFds(op: EventOp) u16 {
    return switch (op) {
        .clipboard_send, .describe => 1,
        else => 0,
    };
}

/// The kind of object a request's header `object_id` must name. Id 0 is the connection.
pub fn requestTarget(op: RequestOp) ObjectKind {
    return switch (op) {
        .hello, .window_create, .buffer_create, .clipboard_offer, .clipboard_request, .set_cursor, .panel_activate, .panel_launch, .launch, .panel_close_all, .panel_keep, .panel_end_window => .connection,
        .buffer_destroy => .buffer,
        .window_destroy, .set_title, .set_min_size, .set_max_size, .attach, .damage, .commit, .ack_configure, .request_raise, .ack_close, .panel_dock, .panel_shape, .close_state => .window,
    };
}

pub fn eventTarget(op: EventOp) ObjectKind {
    return switch (op) {
        .welcome, .clipboard_send, .selection, .protocol_error, .panel_window, .panel_window_gone, .panel_menu, .theme, .panel_program, .panel_closing => .connection,
        .buffer_release => .buffer,
        .configure, .frame_done, .focus_in, .focus_out, .key, .pointer_enter, .pointer_leave, .pointer_motion, .pointer_button, .pointer_axis, .close, .describe => .window,
    };
}

// ---- request payloads ----

pub const Hello = struct { protocol_version: u32, client_name: []const u8 };
pub const NewId = struct { new_id: u32 };
/// Decoded titles are valid UTF-8, at most 256 bytes, with C0, DEL and C1 controls removed.
pub const SetTitle = struct { title: []const u8 };
/// 0 in either field means "no limit".
pub const Size = struct { width: u32, height: u32 };
/// The memfd travels as the message's one descriptor. Sizes are checked here except against
/// the memfd's size, which only the transport adapter knows: see `validateBufferLayout`.
pub const BufferCreate = struct {
    new_id: u32,
    format: Format,
    offset: u64,
    width: u32,
    height: u32,
    stride: u32,
};
/// `buffer` 0 detaches (the window shows nothing after the next commit).
pub const Attach = struct { buffer: u32 };
pub const Damage = struct { rects: []const Rect };
pub const Serial = struct { serial: u32 };
/// `serial` is that of a recent input event the client received.
pub const ClipboardOffer = struct { serial: u32, mime_types: []const []const u8 };
/// The descriptor is the requester's pipe write end; zcomp forwards it in `clipboard_send`.
pub const ClipboardRequest = struct { serial: u32, mime: []const u8 };
/// The panel's window lies along the bottom edge, as wide as the output: `reserve` pixels that
/// other windows are kept off, and `height` in all, 0 for the whole output. While it is higher
/// than its reserve (a menu is open) it has the keyboard and every click. Answered with a `configure`.
pub const PanelDock = struct { reserve: u32, height: u32 };
/// Where in the panel's window there is something, in its pixels: what lies beside it is see-through and need
/// not be drawn, and a click there is for the windows below, unless the window is higher than its reserve. All of
/// it if `width` or `height` is 0. It holds from the next commit on.
pub const PanelShape = struct { x: u32, y: u32, width: u32, height: u32 };
/// Bring forward the window `panel_window` called `window`. `serial` is that of a recent input
/// event the panel received.
pub const PanelActivate = struct { window: u32, serial: u32 };
/// The panel started the process `pid` because its user chose so with the input event `serial`:
/// that process's first window may take the keyboard, unless the user does something else first.
pub const PanelLaunch = struct { pid: u32, serial: u32 };
/// The client, whose window has the keyboard, started the process `pid` because its user chose so
/// with the input event `serial`: that child's first window may take the keyboard, unless the user
/// does something else first. One for each key or click.
pub const Launch = struct { pid: u32, serial: u32 };
pub const CloseAnswer = enum(u32) {
    /// The user has a question to answer first.
    asking = 0,
    /// The user was asked, and the window stays.
    kept = 1,
};
/// What came of the `close` with this serial, after its `ack_close`. A window that just goes says nothing.
pub const CloseState = struct { serial: u32, state: CloseAnswer };
/// For a window that `panel_closing` has just called silent: its client is ended, with what is not saved in it.
pub const PanelEndWindow = struct { window: u32, serial: u32 };
/// `buffer` 0 hides the cursor.
pub const SetCursor = struct { buffer: u32, hot_x: i32, hot_y: i32 };

pub const Request = union(RequestOp) {
    hello: Hello,
    window_create: NewId,
    window_destroy: void,
    set_title: SetTitle,
    set_min_size: Size,
    set_max_size: Size,
    buffer_create: BufferCreate,
    buffer_destroy: void,
    attach: Attach,
    damage: Damage,
    commit: void,
    ack_configure: Serial,
    request_raise: Serial,
    clipboard_offer: ClipboardOffer,
    clipboard_request: ClipboardRequest,
    set_cursor: SetCursor,
    /// "Your `close` with this serial arrived": the client is dealing with it, by closing,
    /// saving first or asking the user. It promises nothing more.
    ack_close: Serial,
    panel_dock: PanelDock,
    panel_activate: PanelActivate,
    panel_launch: PanelLaunch,
    launch: Launch,
    panel_shape: PanelShape,
    close_state: CloseState,
    /// The user wants to leave: every window is asked to close, one after another. `serial` is that of a recent
    /// input event the panel received. Again while that goes on, it brings forward the window that is waited for.
    panel_close_all: Serial,
    /// No further window is asked, and nothing more is told of it.
    panel_keep: void,
    panel_end_window: PanelEndWindow,
};

// ---- event payloads ----

pub const Welcome = struct { version: u32, scale: u32, keymap_name: []const u8 };

pub const WindowStates = packed struct(u32) {
    maximized: bool = false,
    fullscreen: bool = false,
    activated: bool = false,
    resizing: bool = false,
    _reserved: u28 = 0,
};

pub const Configure = struct { serial: u32, width: u32, height: u32, states: WindowStates };
/// `timestamp_ns` is CLOCK_MONOTONIC.
pub const FrameDone = struct { timestamp_ns: u64 };

pub const KeyState = enum(u32) { released = 0, pressed = 1, repeated = 2 };

pub const Modifiers = packed struct(u32) {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    super: bool = false,
    caps_lock: bool = false,
    num_lock: bool = false,
    _reserved: u26 = 0,
};

/// `keycode` is the evdev code; `keysym` and `utf8` are zcomp's layout's resolution of it.
pub const Key = struct {
    serial: u32,
    keycode: u32,
    state: KeyState,
    keysym: u32,
    modifiers: Modifiers,
    utf8: []const u8,
};

/// Pointer coordinates are window-local, 24.8 fixed point.
pub const PointerEnter = struct { serial: u32, x: i32, y: i32 };
pub const PointerLeave = struct { serial: u32 };
pub const PointerMotion = struct { x: i32, y: i32 };
pub const ButtonState = enum(u32) { released = 0, pressed = 1 };
/// `button` is the evdev code (BTN_LEFT = 0x110).
pub const PointerButton = struct { serial: u32, button: u32, state: ButtonState };
pub const Axis = enum(u32) { vertical = 0, horizontal = 1 };
/// `value` is 24.8 fixed point, in pixels.
pub const PointerAxis = struct { axis: Axis, value: i32 };
pub const ClipboardSend = struct { mime: []const u8 };
pub const Selection = struct { mime_types: []const []const u8 };
/// `code` is a `ErrorCode`; `message_serial` is the header serial of the offending message.
pub const ProtocolErrorEvent = struct { code: u32, object_id: u32, message_serial: u32 };

pub const PanelFlags = packed struct(u32) {
    /// It has the keyboard, or will again when the panel gives it back.
    focused: bool = false,
    /// It is off the screen until it is brought forward. Only a client of version 7 is told.
    minimised: bool = false,
    _reserved: u30 = 0,
};
/// A window of another client that is on the output: new, or its title or flags changed.
/// `window` is a number the server gives it, no object id. Titles are as `set_title`'s.
pub const PanelWindow = struct { window: u32, flags: PanelFlags, title: []const u8 };
pub const PanelWindowGone = struct { window: u32 };
/// What the client of `window` called itself in its `hello`: its word, so good for an icon and
/// for nothing that needs to be true. Comes before the first `panel_window` of that window.
pub const PanelProgram = struct { window: u32, name: []const u8 };
pub const ClosingState = enum(u32) {
    /// None is left, and it is over. `window` is 0.
    closed = 0,
    /// This one has a question for the user, and was brought forward.
    asking = 1,
    /// This one does not answer.
    silent = 2,
    /// This one stays, or for 0 nobody could be asked: it is over, and the others were not asked.
    kept = 3,
};
/// How `panel_close_all` goes on.
pub const PanelClosing = struct { window: u32, state: ClosingState };
/// How the desktop looks, by name; the colours are the toolkit's. A name that is not known changes nothing.
pub const Theme = struct { name: []const u8 };

pub const Event = union(EventOp) {
    welcome: Welcome,
    configure: Configure,
    frame_done: FrameDone,
    buffer_release: void,
    focus_in: void,
    focus_out: void,
    key: Key,
    pointer_enter: PointerEnter,
    pointer_leave: PointerLeave,
    pointer_motion: PointerMotion,
    pointer_button: PointerButton,
    pointer_axis: PointerAxis,
    clipboard_send: ClipboardSend,
    selection: Selection,
    protocol_error: ProtocolErrorEvent,
    /// The user asked for this window to close. Answer with `ack_close`.
    close: Serial,
    /// These go to the panel alone, the one connection that was made as the panel's.
    panel_window: PanelWindow,
    panel_window_gone: PanelWindowGone,
    /// The user pressed the key for the panel's menu.
    panel_menu: Serial,
    /// The process that runs the server asks what this window shows: the client writes it into the
    /// memory whose descriptor comes with this, as `zui.describe` has it. No client can ask for it.
    describe: void,
    /// After `welcome`, and again when the user chooses another.
    theme: Theme,
    /// To the panel alone.
    panel_program: PanelProgram,
    panel_closing: PanelClosing,
};

test "opcode ranges do not overlap and round-trip through requestOp/eventOp" {
    var v: u32 = 0;
    while (v <= 0xFFFF) : (v += 1) {
        const r = requestOp(@intCast(v));
        const e = eventOp(@intCast(v));
        try std.testing.expect(r == null or e == null);
        if (r) |op| try std.testing.expectEqual(@as(u16, @intCast(v)), @intFromEnum(op));
        if (e) |op| try std.testing.expectEqual(@as(u16, @intCast(v)), @intFromEnum(op));
    }
    try std.testing.expectEqual(RequestOp.hello, requestOp(1).?);
    try std.testing.expectEqual(@as(?RequestOp, null), requestOp(0));
    try std.testing.expectEqual(@as(?RequestOp, null), requestOp(0x001B));
    try std.testing.expectEqual(@as(?EventOp, null), eventOp(0x8018));
}
