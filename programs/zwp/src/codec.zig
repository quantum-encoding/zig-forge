//! Encoding and decoding of whole datagrams, with every stateless check: framing, opcode,
//! descriptor count, payload size and field rules. Object ownership and the handshake are
//! the session's (session.zig).

const std = @import("std");
const p = @import("protocol.zig");
const wire = @import("wire.zig");
const v = @import("validate.zig");
const ProtocolError = @import("errors.zig").ProtocolError;

pub const EncodeError = ProtocolError || wire.WriteError;

/// Storage the decoder fills for list fields and the sanitised title. A decoded message's
/// slices point into this and into the datagram, so both must outlive it.
pub const Scratch = struct {
    rects: [p.max_damage_rects]p.Rect = undefined,
    mimes: [p.max_mime_types][]const u8 = undefined,
    title: [p.max_title_bytes]u8 = undefined,
};

pub fn Decoded(comptime Body: type) type {
    return struct { header: wire.Header, body: Body };
}

pub fn encodeRequest(buf: []u8, object_id: u32, serial: u32, req: p.Request) EncodeError![]u8 {
    var w = try wire.Writer.init(buf);
    switch (req) {
        .hello => |m| {
            try v.checkClientName(m.client_name);
            try w.int(u32, m.protocol_version);
            try w.string(m.client_name);
        },
        .window_create => |m| try w.int(u32, m.new_id),
        .window_destroy, .buffer_destroy, .commit => {},
        .set_title => |m| {
            try v.checkTitle(m.title);
            try w.string(m.title);
        },
        .set_min_size, .set_max_size => |m| {
            try v.checkSizeLimit(m);
            try w.int(u32, m.width);
            try w.int(u32, m.height);
        },
        .buffer_create => |m| {
            try v.checkBufferCreate(m);
            try w.int(u32, m.new_id);
            try w.int(u32, @intFromEnum(m.format));
            try w.int(u64, m.offset);
            try w.int(u32, m.width);
            try w.int(u32, m.height);
            try w.int(u32, m.stride);
        },
        .attach => |m| try w.int(u32, m.buffer),
        .damage => |m| try writeRects(&w, m.rects),
        .ack_configure, .request_raise, .ack_close => |m| try w.int(u32, m.serial),
        .clipboard_offer => |m| {
            try w.int(u32, m.serial);
            try writeMimes(&w, m.mime_types);
        },
        .clipboard_request => |m| {
            try v.checkMime(m.mime);
            try w.int(u32, m.serial);
            try w.string(m.mime);
        },
        .set_cursor => |m| {
            try w.int(u32, m.buffer);
            try w.int(i32, m.hot_x);
            try w.int(i32, m.hot_y);
        },
        .panel_dock => |m| {
            try v.checkPanelDock(m);
            try w.int(u32, m.reserve);
            try w.int(u32, m.height);
        },
        .panel_activate => |m| {
            try w.int(u32, m.window);
            try w.int(u32, m.serial);
        },
        .panel_launch => |m| {
            try w.int(u32, m.pid);
            try w.int(u32, m.serial);
        },
        .launch => |m| {
            try w.int(u32, m.pid);
            try w.int(u32, m.serial);
        },
        .panel_shape => |m| {
            try v.checkPanelShape(m);
            try w.int(u32, m.x);
            try w.int(u32, m.y);
            try w.int(u32, m.width);
            try w.int(u32, m.height);
        },
        .close_state => |m| {
            try w.int(u32, m.serial);
            try w.int(u32, @intFromEnum(m.state));
        },
        .panel_close_all => |m| try w.int(u32, m.serial),
        .panel_keep => {},
        .panel_end_window => |m| {
            try w.int(u32, m.window);
            try w.int(u32, m.serial);
        },
    }
    return finish(&w, @intFromEnum(req), p.requestFds(req), object_id, serial);
}

pub fn encodeEvent(buf: []u8, object_id: u32, serial: u32, ev: p.Event) EncodeError![]u8 {
    var w = try wire.Writer.init(buf);
    switch (ev) {
        .welcome => |m| {
            try v.checkKeymapName(m.keymap_name);
            try w.int(u32, m.version);
            try w.int(u32, m.scale);
            try w.string(m.keymap_name);
        },
        .configure => |m| {
            try w.int(u32, m.serial);
            try w.int(u32, m.width);
            try w.int(u32, m.height);
            if (m.states._reserved != 0) return error.BadEnum;
            try w.int(u32, @bitCast(m.states));
        },
        .frame_done => |m| try w.int(u64, m.timestamp_ns),
        .buffer_release, .focus_in, .focus_out => {},
        .key => |m| {
            if (m.utf8.len > p.max_key_utf8_bytes) return error.StringTooLong;
            try v.checkUtf8(m.utf8);
            if (m.modifiers._reserved != 0) return error.BadEnum;
            try w.int(u32, m.serial);
            try w.int(u32, m.keycode);
            try w.int(u32, @intFromEnum(m.state));
            try w.int(u32, m.keysym);
            try w.int(u32, @bitCast(m.modifiers));
            try w.string(m.utf8);
        },
        .pointer_enter => |m| {
            try w.int(u32, m.serial);
            try w.int(i32, m.x);
            try w.int(i32, m.y);
        },
        .pointer_leave => |m| try w.int(u32, m.serial),
        .pointer_motion => |m| {
            try w.int(i32, m.x);
            try w.int(i32, m.y);
        },
        .pointer_button => |m| {
            try w.int(u32, m.serial);
            try w.int(u32, m.button);
            try w.int(u32, @intFromEnum(m.state));
        },
        .pointer_axis => |m| {
            try w.int(u32, @intFromEnum(m.axis));
            try w.int(i32, m.value);
        },
        .clipboard_send => |m| {
            try v.checkMime(m.mime);
            try w.string(m.mime);
        },
        .selection => |m| try writeMimes(&w, m.mime_types),
        .protocol_error => |m| {
            try w.int(u32, m.code);
            try w.int(u32, m.object_id);
            try w.int(u32, m.message_serial);
        },
        .close => |m| try w.int(u32, m.serial),
        .panel_window => |m| {
            if (m.flags._reserved != 0) return error.BadEnum;
            try v.checkTitle(m.title);
            try w.int(u32, m.window);
            try w.int(u32, @bitCast(m.flags));
            try w.string(m.title);
        },
        .panel_window_gone => |m| try w.int(u32, m.window),
        .panel_menu => |m| try w.int(u32, m.serial),
        .describe => {},
        .theme => |m| {
            try v.checkKeymapName(m.name);
            try w.string(m.name);
        },
        .panel_program => |m| {
            try v.checkClientName(m.name);
            try w.int(u32, m.window);
            try w.string(m.name);
        },
        .panel_closing => |m| {
            try w.int(u32, m.window);
            try w.int(u32, @intFromEnum(m.state));
        },
    }
    return finish(&w, @intFromEnum(ev), p.eventFds(ev), object_id, serial);
}

fn finish(w: *wire.Writer, opcode: u16, fds: u16, object_id: u32, serial: u32) EncodeError![]u8 {
    const bytes = try w.finish(opcode, fds, object_id, serial);
    if (bytes.len > wire.max_message_size) return error.TooLong;
    return bytes;
}

fn writeRects(w: *wire.Writer, rects: []const p.Rect) EncodeError!void {
    if (rects.len > p.max_damage_rects) return error.TooManyItems;
    try w.int(u32, @intCast(rects.len));
    for (rects) |r| {
        try v.checkRect(r);
        try w.int(i32, r.x);
        try w.int(i32, r.y);
        try w.int(i32, r.width);
        try w.int(i32, r.height);
    }
}

fn writeMimes(w: *wire.Writer, mimes: []const []const u8) EncodeError!void {
    if (mimes.len > p.max_mime_types) return error.TooManyItems;
    try w.int(u32, @intCast(mimes.len));
    for (mimes) |m| {
        try v.checkMime(m);
        try w.string(m);
    }
}

/// Framing, then the opcode, then descriptors; returns the header for the payload decoder.
fn frame(datagram: []const u8, fds_received: usize) ProtocolError!wire.Header {
    if (datagram.len < wire.header_size) return error.TooShort;
    const h = wire.Header.read(datagram[0..wire.header_size]);
    if (h.length != datagram.len) return error.LengthMismatch;
    if (h.length % 8 != 0) return error.LengthUnaligned;
    if (h.length > wire.max_message_size) return error.TooLong;
    if (h.fd_count != fds_received) return error.FdCountMismatch;
    return h;
}

/// `fds_received` is how many descriptors arrived with the datagram (SCM_RIGHTS).
pub fn decodeRequest(datagram: []const u8, fds_received: usize, scratch: *Scratch) ProtocolError!Decoded(p.Request) {
    const h = try frame(datagram, fds_received);
    const op = p.requestOp(h.opcode) orelse return error.UnknownOpcode;
    if (h.fd_count != p.requestFds(op)) return error.FdArity;
    var r: wire.Reader = .{ .bytes = datagram };
    const body: p.Request = switch (op) {
        .hello => blk: {
            const version = try r.int(u32);
            const name = try r.string(p.max_name_bytes);
            try v.checkClientName(name);
            break :blk .{ .hello = .{ .protocol_version = version, .client_name = name } };
        },
        .window_create => .{ .window_create = .{ .new_id = try r.int(u32) } },
        .window_destroy => .window_destroy,
        .buffer_destroy => .buffer_destroy,
        .commit => .commit,
        .set_title => blk: {
            const title = try r.string(p.max_title_bytes);
            try v.checkTitle(title);
            break :blk .{ .set_title = .{ .title = v.sanitizeTitle(title, &scratch.title) } };
        },
        .set_min_size => .{ .set_min_size = try readSize(&r) },
        .set_max_size => .{ .set_max_size = try readSize(&r) },
        .buffer_create => blk: {
            const b: p.BufferCreate = .{
                .new_id = try r.int(u32),
                .format = try readFormat(&r),
                .offset = try r.int(u64),
                .width = try r.int(u32),
                .height = try r.int(u32),
                .stride = try r.int(u32),
            };
            try v.checkBufferCreate(b);
            break :blk .{ .buffer_create = b };
        },
        .attach => .{ .attach = .{ .buffer = try r.int(u32) } },
        .damage => .{ .damage = .{ .rects = try readRects(&r, &scratch.rects) } },
        .ack_configure => .{ .ack_configure = .{ .serial = try r.int(u32) } },
        .request_raise => .{ .request_raise = .{ .serial = try r.int(u32) } },
        .clipboard_offer => blk: {
            const s = try r.int(u32);
            break :blk .{ .clipboard_offer = .{ .serial = s, .mime_types = try readMimes(&r, &scratch.mimes) } };
        },
        .clipboard_request => blk: {
            const s = try r.int(u32);
            const mime = try r.string(p.max_mime_bytes);
            try v.checkMime(mime);
            break :blk .{ .clipboard_request = .{ .serial = s, .mime = mime } };
        },
        .set_cursor => .{ .set_cursor = .{ .buffer = try r.int(u32), .hot_x = try r.int(i32), .hot_y = try r.int(i32) } },
        .ack_close => .{ .ack_close = .{ .serial = try r.int(u32) } },
        .panel_dock => blk: {
            const d: p.PanelDock = .{ .reserve = try r.int(u32), .height = try r.int(u32) };
            try v.checkPanelDock(d);
            break :blk .{ .panel_dock = d };
        },
        .panel_activate => .{ .panel_activate = .{ .window = try r.int(u32), .serial = try r.int(u32) } },
        .panel_launch => .{ .panel_launch = .{ .pid = try r.int(u32), .serial = try r.int(u32) } },
        .launch => .{ .launch = .{ .pid = try r.int(u32), .serial = try r.int(u32) } },
        .panel_shape => blk: {
            const s: p.PanelShape = .{ .x = try r.int(u32), .y = try r.int(u32), .width = try r.int(u32), .height = try r.int(u32) };
            try v.checkPanelShape(s);
            break :blk .{ .panel_shape = s };
        },
        .close_state => .{ .close_state = .{ .serial = try r.int(u32), .state = try readEnum(p.CloseAnswer, &r) } },
        .panel_close_all => .{ .panel_close_all = .{ .serial = try r.int(u32) } },
        .panel_keep => .panel_keep,
        .panel_end_window => .{ .panel_end_window = .{ .window = try r.int(u32), .serial = try r.int(u32) } },
    };
    try r.end();
    return .{ .header = h, .body = body };
}

pub fn decodeEvent(datagram: []const u8, fds_received: usize, scratch: *Scratch) ProtocolError!Decoded(p.Event) {
    const h = try frame(datagram, fds_received);
    const op = p.eventOp(h.opcode) orelse return error.UnknownOpcode;
    if (h.fd_count != p.eventFds(op)) return error.FdArity;
    var r: wire.Reader = .{ .bytes = datagram };
    const body: p.Event = switch (op) {
        .welcome => blk: {
            const version = try r.int(u32);
            const scale = try r.int(u32);
            const keymap = try r.string(p.max_name_bytes);
            try v.checkKeymapName(keymap);
            break :blk .{ .welcome = .{ .version = version, .scale = scale, .keymap_name = keymap } };
        },
        .configure => .{ .configure = .{
            .serial = try r.int(u32),
            .width = try r.int(u32),
            .height = try r.int(u32),
            .states = try readFlags(p.WindowStates, &r),
        } },
        .frame_done => .{ .frame_done = .{ .timestamp_ns = try r.int(u64) } },
        .buffer_release => .buffer_release,
        .focus_in => .focus_in,
        .focus_out => .focus_out,
        .key => blk: {
            const serial = try r.int(u32);
            const keycode = try r.int(u32);
            const state = try readEnum(p.KeyState, &r);
            const keysym = try r.int(u32);
            const mods = try readFlags(p.Modifiers, &r);
            const text = try r.string(p.max_key_utf8_bytes);
            try v.checkUtf8(text);
            break :blk .{ .key = .{ .serial = serial, .keycode = keycode, .state = state, .keysym = keysym, .modifiers = mods, .utf8 = text } };
        },
        .pointer_enter => .{ .pointer_enter = .{ .serial = try r.int(u32), .x = try r.int(i32), .y = try r.int(i32) } },
        .pointer_leave => .{ .pointer_leave = .{ .serial = try r.int(u32) } },
        .pointer_motion => .{ .pointer_motion = .{ .x = try r.int(i32), .y = try r.int(i32) } },
        .pointer_button => .{ .pointer_button = .{
            .serial = try r.int(u32),
            .button = try r.int(u32),
            .state = try readEnum(p.ButtonState, &r),
        } },
        .pointer_axis => .{ .pointer_axis = .{ .axis = try readEnum(p.Axis, &r), .value = try r.int(i32) } },
        .clipboard_send => blk: {
            const mime = try r.string(p.max_mime_bytes);
            try v.checkMime(mime);
            break :blk .{ .clipboard_send = .{ .mime = mime } };
        },
        .selection => .{ .selection = .{ .mime_types = try readMimes(&r, &scratch.mimes) } },
        .protocol_error => .{ .protocol_error = .{
            .code = try r.int(u32),
            .object_id = try r.int(u32),
            .message_serial = try r.int(u32),
        } },
        .close => .{ .close = .{ .serial = try r.int(u32) } },
        .panel_window => blk: {
            const window = try r.int(u32);
            const flags = try readFlags(p.PanelFlags, &r);
            const title = try r.string(p.max_title_bytes);
            try v.checkTitle(title);
            break :blk .{ .panel_window = .{ .window = window, .flags = flags, .title = v.sanitizeTitle(title, &scratch.title) } };
        },
        .panel_window_gone => .{ .panel_window_gone = .{ .window = try r.int(u32) } },
        .panel_menu => .{ .panel_menu = .{ .serial = try r.int(u32) } },
        .describe => .describe,
        .theme => blk: {
            const name = try r.string(p.max_name_bytes);
            try v.checkKeymapName(name);
            break :blk .{ .theme = .{ .name = name } };
        },
        .panel_program => blk: {
            const window = try r.int(u32);
            const name = try r.string(p.max_name_bytes);
            try v.checkClientName(name);
            break :blk .{ .panel_program = .{ .window = window, .name = name } };
        },
        .panel_closing => .{ .panel_closing = .{ .window = try r.int(u32), .state = try readEnum(p.ClosingState, &r) } },
    };
    try r.end();
    return .{ .header = h, .body = body };
}

fn readSize(r: *wire.Reader) ProtocolError!p.Size {
    const s: p.Size = .{ .width = try r.int(u32), .height = try r.int(u32) };
    try v.checkSizeLimit(s);
    return s;
}

fn readFormat(r: *wire.Reader) ProtocolError!p.Format {
    return switch (try r.int(u32)) {
        @intFromEnum(p.Format.argb8888) => .argb8888,
        @intFromEnum(p.Format.xrgb8888) => .xrgb8888,
        else => error.BadEnum,
    };
}

/// For the enums numbered 0..n with no gaps.
fn readEnum(comptime E: type, r: *wire.Reader) ProtocolError!E {
    const raw = try r.int(u32);
    const max = comptime blk: {
        var m: u32 = 0;
        for (std.enums.values(E)) |e| m = @max(m, @intFromEnum(e));
        break :blk m;
    };
    if (raw > max) return error.BadEnum;
    return @enumFromInt(raw);
}

/// A flag word whose reserved bits must be zero.
fn readFlags(comptime F: type, r: *wire.Reader) ProtocolError!F {
    const flags: F = @bitCast(try r.int(u32));
    if (flags._reserved != 0) return error.BadEnum;
    return flags;
}

fn readRects(r: *wire.Reader, out: *[p.max_damage_rects]p.Rect) ProtocolError![]const p.Rect {
    const n = try r.int(u32);
    if (n > p.max_damage_rects) return error.TooManyItems;
    for (out[0..n]) |*rect| {
        rect.* = .{ .x = try r.int(i32), .y = try r.int(i32), .width = try r.int(i32), .height = try r.int(i32) };
        try v.checkRect(rect.*);
    }
    return out[0..n];
}

fn readMimes(r: *wire.Reader, out: *[p.max_mime_types][]const u8) ProtocolError![]const []const u8 {
    const n = try r.int(u32);
    if (n > p.max_mime_types) return error.TooManyItems;
    for (out[0..n]) |*m| {
        m.* = try r.string(p.max_mime_bytes);
        try v.checkMime(m.*);
    }
    return out[0..n];
}
