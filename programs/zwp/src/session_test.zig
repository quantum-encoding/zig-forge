//! The session rules: handshake, version negotiation, object ownership and kinds, new ids,
//! limits, and the client's view of events.

const std = @import("std");
const p = @import("protocol.zig");
const codec = @import("codec.zig");
const session = @import("session.zig");
const objects = @import("objects.zig");

const testing = std.testing;

const Server = struct {
    s: session.ServerSession,
    scratch: codec.Scratch = .{},
    buf: [1024]u8 = undefined,
    serial: u32 = 0,

    fn init(limits: objects.Limits) !Server {
        return .{ .s = try session.ServerSession.init(testing.allocator, limits) };
    }

    fn deinit(t: *Server) void {
        t.s.deinit(testing.allocator);
    }

    fn send(t: *Server, object_id: u32, req: p.Request) !p.Request {
        t.serial += 1;
        const bytes = try codec.encodeRequest(&t.buf, object_id, t.serial, req);
        return (try t.s.receive(bytes, p.requestFds(req), &t.scratch)).body;
    }

    fn hello(t: *Server) !void {
        _ = try t.send(0, .{ .hello = .{ .protocol_version = p.version_max, .client_name = "test" } });
    }
};

fn bc(id: u32) p.Request {
    return .{ .buffer_create = .{ .new_id = id, .format = .argb8888, .offset = 0, .width = 1, .height = 1, .stride = 4 } };
}

test "handshake: nothing before hello" {
    var t = try Server.init(.{});
    defer t.deinit();
    try testing.expectError(error.HelloRequired, t.send(0, .{ .window_create = .{ .new_id = 1 } }));
    try testing.expectError(error.HelloRequired, t.send(0, bc(1)));
    try t.hello();
    _ = try t.send(0, .{ .window_create = .{ .new_id = 1 } });
}

test "handshake: a second hello is refused" {
    var t = try Server.init(.{});
    defer t.deinit();
    try t.hello();
    try testing.expectError(error.DuplicateHello, t.send(0, .{ .hello = .{ .protocol_version = 1, .client_name = "again" } }));
}

test "handshake: versions are negotiated, never assumed" {
    var t = try Server.init(.{});
    defer t.deinit();
    try testing.expectError(error.UnsupportedVersion, t.send(0, .{ .hello = .{ .protocol_version = 0, .client_name = "old" } }));
    try testing.expectEqual(@as(u32, 0), t.s.version);
    _ = try t.send(0, .{ .hello = .{ .protocol_version = 9, .client_name = "new" } });
    try testing.expectEqual(p.version_max, t.s.version);
    const w = t.s.welcome(2, "us");
    try testing.expectEqual(p.version_max, w.welcome.version);
    try testing.expectEqual(@as(u32, 2), w.welcome.scale);
}

test "hello must target the connection" {
    var t = try Server.init(.{});
    defer t.deinit();
    try testing.expectError(error.NotOwned, t.send(5, .{ .hello = .{ .protocol_version = 1, .client_name = "x" } }));
}

test "ownership: an object id the client never created" {
    var t = try Server.init(.{});
    defer t.deinit();
    try t.hello();
    try testing.expectError(error.NotOwned, t.send(5, .{ .set_title = .{ .title = "x" } }));
    try testing.expectError(error.NotOwned, t.send(5, .commit));
    try testing.expectError(error.NotOwned, t.send(5, .buffer_destroy));
}

test "ownership: an object of the wrong kind for the message" {
    var t = try Server.init(.{});
    defer t.deinit();
    try t.hello();
    _ = try t.send(0, bc(3));
    _ = try t.send(0, .{ .window_create = .{ .new_id = 4 } });
    try testing.expectError(error.WrongObjectKind, t.send(3, .{ .set_title = .{ .title = "x" } }));
    try testing.expectError(error.WrongObjectKind, t.send(4, .buffer_destroy));
    try testing.expectError(error.WrongObjectKind, t.send(4, .{ .window_create = .{ .new_id = 5 } }));
    try testing.expectError(error.WrongObjectKind, t.send(3, .{ .clipboard_offer = .{ .serial = 1, .mime_types = &.{"text/plain"} } }));
}

test "versions: a version 1 connection has no close or ack_close" {
    var t = try Server.init(.{});
    defer t.deinit();
    _ = try t.send(0, .{ .hello = .{ .protocol_version = 1, .client_name = "old" } });
    try testing.expectEqual(@as(u32, 1), t.s.version);
    _ = try t.send(0, .{ .window_create = .{ .new_id = 1 } });
    try testing.expectError(error.UnknownOpcode, t.send(1, .{ .ack_close = .{ .serial = 1 } }));

    var c = try Client.init();
    defer c.deinit();
    _ = try c.get(0, .{ .welcome = .{ .version = 1, .scale = 1, .keymap_name = "us" } });
    try c.s.sent(0, .{ .window_create = .{ .new_id = 1 } });
    try testing.expectError(error.UnknownOpcode, c.get(1, .{ .close = .{ .serial = 1 } }));
}

test "versions: close and ack_close name the client's own window in version 2" {
    var t = try Server.init(.{});
    defer t.deinit();
    try t.hello();
    _ = try t.send(0, .{ .window_create = .{ .new_id = 1 } });
    _ = try t.send(1, .{ .ack_close = .{ .serial = 7 } });
    try testing.expectError(error.NotOwned, t.send(2, .{ .ack_close = .{ .serial = 7 } }));
    try testing.expectError(error.WrongObjectKind, t.send(0, .{ .ack_close = .{ .serial = 7 } }));
}

test "versions: a version 2 connection has no panel messages" {
    var t = try Server.init(.{});
    defer t.deinit();
    _ = try t.send(0, .{ .hello = .{ .protocol_version = 2, .client_name = "old" } });
    _ = try t.send(0, .{ .window_create = .{ .new_id = 1 } });
    try testing.expectError(error.UnknownOpcode, t.send(1, .{ .panel_dock = .{ .reserve = 30, .height = 30 } }));
    try testing.expectError(error.UnknownOpcode, t.send(0, .{ .panel_activate = .{ .window = 1, .serial = 1 } }));

    var c = try Client.init();
    defer c.deinit();
    _ = try c.get(0, .{ .welcome = .{ .version = 2, .scale = 1, .keymap_name = "us" } });
    try testing.expectError(error.UnknownOpcode, c.get(0, .{ .panel_window = .{ .window = 1, .flags = .{}, .title = "x" } }));
    try testing.expectError(error.UnknownOpcode, c.get(0, .{ .panel_window_gone = .{ .window = 1 } }));
}

test "versions: a client that is not the panel names what it started from version 5 on" {
    for ([_]u32{ 4, 5 }) |version| {
        var t = try Server.init(.{});
        defer t.deinit();
        _ = try t.send(0, .{ .hello = .{ .protocol_version = version, .client_name = "x" } });
        const got = t.send(0, .{ .launch = .{ .pid = 7, .serial = 1 } });
        if (version < 5) try testing.expectError(error.UnknownOpcode, got) else _ = try got;
    }
}

test "versions: launching and the menu's key are version 4's" {
    var t = try Server.init(.{});
    defer t.deinit();
    _ = try t.send(0, .{ .hello = .{ .protocol_version = 3, .client_name = "old" } });
    try testing.expectError(error.UnknownOpcode, t.send(0, .{ .panel_launch = .{ .pid = 7, .serial = 1 } }));
    var new = try Server.init(.{});
    defer new.deinit();
    try new.hello();
    _ = try new.send(0, .{ .window_create = .{ .new_id = 1 } });
    _ = try new.send(0, .{ .panel_launch = .{ .pid = 7, .serial = 1 } });
    try testing.expectError(error.WrongObjectKind, new.send(1, .{ .panel_launch = .{ .pid = 7, .serial = 1 } }));

    var c = try Client.init();
    defer c.deinit();
    _ = try c.get(0, .{ .welcome = .{ .version = 3, .scale = 1, .keymap_name = "us" } });
    try testing.expectError(error.UnknownOpcode, c.get(0, .{ .panel_menu = .{ .serial = 1 } }));
}

test "versions: describe is version 6's, and to a window" {
    var c = try Client.init();
    defer c.deinit();
    _ = try c.get(0, .{ .welcome = .{ .version = 5, .scale = 1, .keymap_name = "us" } });
    try testing.expectError(error.UnknownOpcode, c.get(1, .describe));
    var new = try Client.init();
    defer new.deinit();
    _ = try new.get(0, .{ .welcome = .{ .version = 6, .scale = 1, .keymap_name = "us" } });
    try testing.expectError(error.WrongObjectKind, new.get(0, .describe));
}

test "versions: the theme, and the panel's shape and programs, are version 7's" {
    for ([_]u32{ 6, 7 }) |version| {
        var t = try Server.init(.{});
        defer t.deinit();
        _ = try t.send(0, .{ .hello = .{ .protocol_version = version, .client_name = "x" } });
        _ = try t.send(0, .{ .window_create = .{ .new_id = 1 } });
        const shape: p.Request = .{ .panel_shape = .{ .x = 10, .y = 6, .width = 300, .height = 68 } };
        var c = try Client.init();
        defer c.deinit();
        _ = try c.get(0, .{ .welcome = .{ .version = version, .scale = 1, .keymap_name = "us" } });
        const theme: p.Event = .{ .theme = .{ .name = "dark" } };
        const program: p.Event = .{ .panel_program = .{ .window = 3, .name = "files" } };
        if (version < 7) {
            try testing.expectError(error.UnknownOpcode, t.send(1, shape));
            try testing.expectError(error.UnknownOpcode, c.get(0, theme));
            try testing.expectError(error.UnknownOpcode, c.get(0, program));
            continue;
        }
        _ = try t.send(1, shape);
        try testing.expectError(error.WrongObjectKind, t.send(0, shape));
        try testing.expectError(error.SizeTooLarge, t.send(1, .{ .panel_shape = .{ .x = 0, .y = 0, .width = p.max_dimension + 1, .height = 1 } }));
        try testing.expectEqualStrings("dark", (try c.get(0, theme)).body.theme.name);
        try testing.expectError(error.BadString, c.get(0, .{ .theme = .{ .name = "" } }));
        try testing.expectEqualStrings("files", (try c.get(0, program)).body.panel_program.name);
    }
}

test "versions: what came of a close, and closing all windows, are version 8's" {
    for ([_]u32{ 7, 8 }) |version| {
        var t = try Server.init(.{});
        defer t.deinit();
        _ = try t.send(0, .{ .hello = .{ .protocol_version = version, .client_name = "x" } });
        _ = try t.send(0, .{ .window_create = .{ .new_id = 1 } });
        const state: p.Request = .{ .close_state = .{ .serial = 3, .state = .kept } };
        const rest = [_]p.Request{ .{ .panel_close_all = .{ .serial = 1 } }, .panel_keep, .{ .panel_end_window = .{ .window = 9, .serial = 1 } } };
        var c = try Client.init();
        defer c.deinit();
        _ = try c.get(0, .{ .welcome = .{ .version = version, .scale = 1, .keymap_name = "us" } });
        const closing: p.Event = .{ .panel_closing = .{ .window = 9, .state = .silent } };
        if (version < 8) {
            try testing.expectError(error.UnknownOpcode, t.send(1, state));
            for (rest) |r| try testing.expectError(error.UnknownOpcode, t.send(0, r));
            try testing.expectError(error.UnknownOpcode, c.get(0, closing));
            continue;
        }
        _ = try t.send(1, state);
        try testing.expectError(error.WrongObjectKind, t.send(0, state));
        for (rest) |r| {
            _ = try t.send(0, r);
            try testing.expectError(error.WrongObjectKind, t.send(1, r));
        }
        try testing.expectEqual(p.ClosingState.silent, (try c.get(0, closing)).body.panel_closing.state);
    }
}

test "panel: a dock names a window, the rest the connection, and the sizes are checked" {
    var t = try Server.init(.{});
    defer t.deinit();
    try t.hello();
    _ = try t.send(0, .{ .window_create = .{ .new_id = 1 } });
    _ = try t.send(1, .{ .panel_dock = .{ .reserve = 30, .height = 0 } });
    // The number of another client's window: no object of this one.
    _ = try t.send(0, .{ .panel_activate = .{ .window = 77, .serial = 1 } });
    try testing.expectError(error.WrongObjectKind, t.send(0, .{ .panel_dock = .{ .reserve = 30, .height = 30 } }));
    try testing.expectError(error.WrongObjectKind, t.send(1, .{ .panel_activate = .{ .window = 1, .serial = 1 } }));
    try testing.expectError(error.ZeroSize, t.send(1, .{ .panel_dock = .{ .reserve = 0, .height = 30 } }));
    try testing.expectError(error.RectOverflow, t.send(1, .{ .panel_dock = .{ .reserve = 30, .height = 29 } }));
    try testing.expectError(error.SizeTooLarge, t.send(1, .{ .panel_dock = .{ .reserve = p.max_dimension + 1, .height = 0 } }));
    try testing.expectError(error.SizeTooLarge, t.send(1, .{ .panel_dock = .{ .reserve = 1, .height = p.max_dimension + 1 } }));

    var c = try Client.init();
    defer c.deinit();
    _ = try c.get(0, .{ .welcome = .{ .version = 3, .scale = 1, .keymap_name = "us" } });
    const got = try c.get(0, .{ .panel_window = .{ .window = 9, .flags = .{ .focused = true }, .title = "a\x07b" } });
    try testing.expectEqualStrings("ab", got.body.panel_window.title);
}

test "ownership: object arguments of attach and set_cursor" {
    var t = try Server.init(.{});
    defer t.deinit();
    try t.hello();
    _ = try t.send(0, .{ .window_create = .{ .new_id = 1 } });
    _ = try t.send(0, bc(2));
    try testing.expectError(error.NotOwned, t.send(1, .{ .attach = .{ .buffer = 9 } }));
    try testing.expectError(error.WrongObjectKind, t.send(1, .{ .attach = .{ .buffer = 1 } }));
    _ = try t.send(1, .{ .attach = .{ .buffer = 2 } });
    _ = try t.send(1, .{ .attach = .{ .buffer = 0 } });
    try testing.expectError(error.NotOwned, t.send(0, .{ .set_cursor = .{ .buffer = 9, .hot_x = 0, .hot_y = 0 } }));
    try testing.expectError(error.WrongObjectKind, t.send(0, .{ .set_cursor = .{ .buffer = 1, .hot_x = 0, .hot_y = 0 } }));
    _ = try t.send(0, .{ .set_cursor = .{ .buffer = 2, .hot_x = 0, .hot_y = 0 } });
    _ = try t.send(0, .{ .set_cursor = .{ .buffer = 0, .hot_x = 0, .hot_y = 0 } });
}

test "new ids: fresh, non-zero, and in the client's range" {
    var t = try Server.init(.{});
    defer t.deinit();
    try t.hello();
    _ = try t.send(0, .{ .window_create = .{ .new_id = 5 } });
    try testing.expectError(error.IdInUse, t.send(0, .{ .window_create = .{ .new_id = 5 } }));
    try testing.expectError(error.IdInUse, t.send(0, bc(5)));
    try testing.expectError(error.IdOutOfRange, t.send(0, .{ .window_create = .{ .new_id = 0 } }));
    try testing.expectError(error.IdOutOfRange, t.send(0, bc(objects.first_server_id)));
    try testing.expectError(error.IdOutOfRange, t.send(0, bc(0xFFFF_FFFF)));
    _ = try t.send(0, bc(objects.first_server_id - 1));
}

test "limits: windows and buffers per client" {
    var t = try Server.init(.{ .max_windows = 2, .max_buffers = 1 });
    defer t.deinit();
    try t.hello();
    _ = try t.send(0, .{ .window_create = .{ .new_id = 1 } });
    _ = try t.send(0, .{ .window_create = .{ .new_id = 2 } });
    try testing.expectError(error.LimitExceeded, t.send(0, .{ .window_create = .{ .new_id = 3 } }));
    _ = try t.send(0, bc(10));
    try testing.expectError(error.LimitExceeded, t.send(0, bc(11)));
    _ = try t.send(1, .window_destroy);
    _ = try t.send(0, .{ .window_create = .{ .new_id = 3 } });
    _ = try t.send(10, .buffer_destroy);
    _ = try t.send(0, bc(11));
}

test "destroy: the id is gone afterwards and may be reused" {
    var t = try Server.init(.{});
    defer t.deinit();
    try t.hello();
    _ = try t.send(0, .{ .window_create = .{ .new_id = 7 } });
    _ = try t.send(7, .window_destroy);
    try testing.expectError(error.NotOwned, t.send(7, .commit));
    try testing.expectError(error.NotOwned, t.send(7, .window_destroy));
    _ = try t.send(0, bc(7));
    _ = try t.send(7, .buffer_destroy);
}

test "a refused request leaves the object table unchanged" {
    var t = try Server.init(.{ .max_windows = 1, .max_buffers = 1 });
    defer t.deinit();
    try t.hello();
    try testing.expectError(error.IdOutOfRange, t.send(0, .{ .window_create = .{ .new_id = 0 } }));
    _ = try t.send(0, .{ .window_create = .{ .new_id = 1 } });
    try testing.expectError(error.LimitExceeded, t.send(0, .{ .window_create = .{ .new_id = 2 } }));
    try testing.expectError(error.NotOwned, t.send(2, .commit));
    try testing.expectEqual(@as(u32, 1), t.s.objects.windows);
}

test "codec errors surface through the session" {
    var t = try Server.init(.{});
    defer t.deinit();
    try t.hello();
    var scratch: codec.Scratch = .{};
    const bytes = try codec.encodeRequest(&t.buf, 0, 1, bc(3));
    try testing.expectError(error.FdCountMismatch, t.s.receive(bytes, 0, &scratch));
    try testing.expectEqual(@as(?p.ObjectKind, null), t.s.objects.kindOf(3));
}

// ---- client side ----

const Client = struct {
    s: session.ClientSession,
    scratch: codec.Scratch = .{},
    buf: [1024]u8 = undefined,

    fn init() !Client {
        return .{ .s = try session.ClientSession.init(testing.allocator, .{}) };
    }

    fn deinit(t: *Client) void {
        t.s.deinit(testing.allocator);
    }

    fn get(t: *Client, object_id: u32, ev: p.Event) !session.ClientSession.Received {
        const bytes = try codec.encodeEvent(&t.buf, object_id, 1, ev);
        return t.s.receive(bytes, p.eventFds(ev), &t.scratch);
    }

    fn welcome(t: *Client) !void {
        _ = try t.get(0, .{ .welcome = .{ .version = 1, .scale = 1, .keymap_name = "us" } });
    }
};

test "client: nothing but welcome or protocol_error before welcome" {
    var c = try Client.init();
    defer c.deinit();
    try testing.expectError(error.HelloRequired, c.get(0, .{ .selection = .{ .mime_types = &.{} } }));
    _ = try c.get(0, .{ .protocol_error = .{ .code = 1, .object_id = 0, .message_serial = 1 } });
    try c.welcome();
    try testing.expectEqual(@as(u32, 1), c.s.version);
    try testing.expectError(error.DuplicateHello, c.welcome());
}

test "client: a welcome version outside what this library speaks" {
    var c = try Client.init();
    defer c.deinit();
    try testing.expectError(error.UnsupportedVersion, c.get(0, .{ .welcome = .{ .version = p.version_max + 1, .scale = 1, .keymap_name = "us" } }));
    try testing.expectError(error.UnsupportedVersion, c.get(0, .{ .welcome = .{ .version = 0, .scale = 1, .keymap_name = "us" } }));
}

test "client: events for its own objects, of the right kind; destroyed ones are stale" {
    var c = try Client.init();
    defer c.deinit();
    try c.welcome();
    try c.s.sent(0, .{ .window_create = .{ .new_id = 1 } });
    try c.s.sent(0, bc(2));
    const fd = try c.get(1, .{ .frame_done = .{ .timestamp_ns = 5 } });
    try testing.expect(!fd.stale);
    try testing.expectError(error.WrongObjectKind, c.get(2, .focus_in));
    try testing.expectError(error.WrongObjectKind, c.get(1, .buffer_release));
    try testing.expectError(error.WrongObjectKind, c.get(1, .{ .selection = .{ .mime_types = &.{} } }));
    try c.s.sent(2, .buffer_destroy);
    const late = try c.get(2, .buffer_release);
    try testing.expect(late.stale);
    try testing.expect((try c.get(9, .focus_out)).stale);
}

test "client: sent() refuses what the server would refuse" {
    var c = try Client.init();
    defer c.deinit();
    try c.s.sent(0, .{ .window_create = .{ .new_id = 1 } });
    try testing.expectError(error.IdInUse, c.s.sent(0, .{ .window_create = .{ .new_id = 1 } }));
    try testing.expectError(error.IdOutOfRange, c.s.sent(0, bc(0)));
    try testing.expectError(error.NotOwned, c.s.sent(4, .window_destroy));
}
