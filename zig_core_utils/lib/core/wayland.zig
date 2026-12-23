//! The selections of Wayland, by the protocols for clipboard managers: the staging
//! ext-data-control-v1, and wlr-data-control, from which that was made and whose
//! messages are the same. They need no window; a compositor without them, such as
//! GNOME's, keeps the clipboard from programs in the background.
//!
//! As in X11 the program that copied hands the data to each who pastes.

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");
const local = @import("local.zig");

pub const Error = sys.Error || error{ NoDisplay, NoManager, Protocol, Closed, Timeout, Empty };

const mimes = [_][]const u8{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "TEXT", "STRING" };

// Objects that this program makes, in the order in which it does, as the server wants
// no gaps. Its own have high numbers.
const display = 1;
const registry = 2;
const first_sync = 3;
const seat = 4;
const manager = 5;
const device = 6;
const source = 7;
/// Used by turns with `source`, as only a copy has one.
const sync_without_source = 7;
const sync_with_source = 8;

pub const Connection = struct {
    fd: sys.fd_t,
    primary: bool,
    buf: std.ArrayListUnmanaged(u8) = .empty,
    files: std.ArrayListUnmanaged(sys.fd_t) = .empty,

    const Message = struct { object: u32, opcode: u16, args: []const u8 };

    pub fn open(primary: bool) Error!Connection {
        const name = core.getenv("WAYLAND_DISPLAY") orelse return error.NoDisplay;
        if (name.len == 0) return error.NoDisplay;
        const path = if (name[0] == '/') name else core.join(core.getenv("XDG_RUNTIME_DIR") orelse return error.NoDisplay, name);
        var w: Connection = .{ .fd = try local.connect(path, false), .primary = primary };
        errdefer sys.close(w.fd);
        try w.bind();
        return w;
    }

    fn bind(w: *Connection) Error!void {
        var r: Request = .init(display, 1);
        r.word(registry);
        try w.send(&r, null);
        try w.sync(first_sync);
        var found: struct { seat: u32 = 0, name: u32 = 0, version: u32 = 0, ext: bool = false } = .{};
        while (true) {
            const m = try w.next(5000) orelse return error.Timeout;
            defer w.used(m);
            if (m.object == first_sync) break;
            if (m.object != registry or m.opcode != 0) continue;
            var a: Args = .{ .b = m.args };
            const n = try a.word();
            const interface = try a.string();
            const version = try a.word();
            if (std.mem.eql(u8, interface, "wl_seat")) {
                if (found.seat == 0) found.seat = n;
            } else if (std.mem.eql(u8, interface, "ext_data_control_manager_v1")) {
                found.name = n;
                // Its first version has what the second of the other has.
                found.version = 1;
                found.ext = true;
            } else if (!found.ext and std.mem.eql(u8, interface, "zwlr_data_control_manager_v1")) {
                found.name = n;
                found.version = @min(version, 2);
            }
        }
        if (found.seat == 0 or found.name == 0 or (w.primary and !found.ext and found.version < 2)) return error.NoManager;
        try w.take(found.seat, "wl_seat", 1, seat);
        try w.take(found.name, if (found.ext) "ext_data_control_manager_v1" else "zwlr_data_control_manager_v1", found.version, manager);
    }

    fn take(w: *Connection, name: u32, interface: []const u8, version: u32, id: u32) Error!void {
        var r: Request = .init(registry, 0);
        r.word(name);
        r.string(interface);
        r.word(version);
        r.word(id);
        try w.send(&r, null);
    }

    fn sync(w: *Connection, id: u32) Error!void {
        var r: Request = .init(display, 0);
        r.word(id);
        try w.send(&r, null);
    }

    fn getDevice(w: *Connection) Error!void {
        var r: Request = .init(manager, 1);
        r.word(device);
        r.word(seat);
        try w.send(&r, null);
    }

    fn send(w: *Connection, r: *Request, file: ?sys.fd_t) Error!void {
        std.mem.writeInt(u32, r.b[4..8], @as(u32, @intCast(r.n)) << 16 | r.opcode, .little);
        try local.send(w.fd, r.b[0..r.n], file);
    }

    /// A whole message, or null after so many milliseconds. `used` must follow.
    fn next(w: *Connection, ms: i32) Error!?Message {
        while (true) {
            const b = w.buf.items;
            if (b.len >= 8) {
                const head = get32(b, 4);
                const n: usize = head >> 16;
                if (n < 8 or n % 4 != 0) return error.Protocol;
                if (b.len >= n) {
                    const m: Message = .{ .object = get32(b, 0), .opcode = @truncate(head), .args = b[8..n] };
                    // An error from the server ends the connection.
                    if (m.object == display and m.opcode == 0) return error.Protocol;
                    return m;
                }
            }
            var p = [_]local.Poll{.{ .fd = w.fd, .events = 1, .revents = 0 }};
            if (!try local.poll(&p, ms)) return null;
            try w.read();
        }
    }

    fn used(w: *Connection, m: Message) void {
        const n = m.args.len + 8;
        std.mem.copyForwards(u8, w.buf.items[0 .. w.buf.items.len - n], w.buf.items[n..]);
        w.buf.items.len -= n;
    }

    fn read(w: *Connection) Error!void {
        w.buf.ensureUnusedCapacity(core.arena, 1 << 16) catch core.oom();
        const n = try local.receive(w.fd, w.buf.unusedCapacitySlice(), &w.files);
        if (n == 0) return error.Closed;
        w.buf.items.len += n;
    }

    // ── Copying ─────────────────────────────────────────────────────────────

    /// Become the source of the selection, or without data leave it empty.
    pub fn own(w: *Connection, with_data: bool) Error!void {
        try w.getDevice();
        if (with_data) {
            var r: Request = .init(manager, 0);
            r.word(source);
            try w.send(&r, null);
            for (mimes) |m| {
                r = .init(source, 0);
                r.string(m);
                try w.send(&r, null);
            }
        }
        var r: Request = .init(device, if (w.primary) 2 else 0);
        r.word(if (with_data) source else 0);
        try w.send(&r, null);
        // An answer to this shows that there was no error before it.
        const done: u32 = if (with_data) sync_with_source else sync_without_source;
        try w.sync(done);
        while (true) {
            const m = try w.next(5000) orelse return error.Timeout;
            if (m.object == done) return w.used(m);
            // What is asked for this early is left for `serve`.
            if (with_data and m.object == source) return;
            w.used(m);
        }
    }

    const Transfer = struct { fd: sys.fd_t, rest: []const u8 };

    /// Hand `data` to those who ask, until something else is copied.
    pub fn serve(w: *Connection, data: []const u8) Error!void {
        var transfers: std.ArrayListUnmanaged(Transfer) = .empty;
        var current = true;
        while (true) {
            while (w.buf.items.len >= 8 and w.buf.items.len >= get32(w.buf.items, 4) >> 16) {
                const m = try w.next(0) orelse break;
                defer w.used(m);
                if (m.object == device and m.opcode == 2) current = false;
                if (m.object != source) continue;
                if (m.opcode == 1) {
                    current = false;
                } else if (m.opcode == 0) {
                    if (w.files.items.len == 0) return error.Protocol;
                    const fd = w.files.orderedRemove(0);
                    if (transfers.items.len >= 64 or data.len == 0) {
                        sys.close(fd);
                        continue;
                    }
                    local.setNonblocking(fd) catch {};
                    transfers.append(core.arena, .{ .fd = fd, .rest = data }) catch core.oom();
                }
            }
            if (!current and transfers.items.len == 0) return;
            var polls: [65]local.Poll = undefined;
            polls[0] = .{ .fd = if (current) w.fd else -1, .events = 1, .revents = 0 };
            for (transfers.items, polls[1..][0..transfers.items.len]) |t, *p| p.* = .{ .fd = t.fd, .events = 4, .revents = 0 };
            const n = transfers.items.len;
            // One who does not read is given up once the data is out of date.
            if (!try local.poll(polls[0 .. n + 1], if (current) -1 else 10000)) return;
            var i = n;
            while (i > 0) {
                i -= 1;
                if (polls[i + 1].revents == 0) continue;
                const t = &transfers.items[i];
                const k = sys.write(t.fd, t.rest) catch |e| if (e == error.EAGAIN) 0 else t.rest.len;
                t.rest = t.rest[k..];
                if (t.rest.len > 0) continue;
                sys.close(t.fd);
                _ = transfers.swapRemove(i);
            }
            if (polls[0].revents == 0) continue;
            w.read() catch |e| switch (e) {
                error.Closed, error.ECONNRESET => return,
                else => return e,
            };
        }
    }

    // ── Pasting ─────────────────────────────────────────────────────────────

    /// Write the selection to `sink`.
    pub fn paste(w: *Connection, sink: anytype) Error!void {
        try w.getDevice();
        try w.sync(sync_without_source);
        // Offers are announced with their types, and then one is made the selection.
        const Offer = struct { id: u32, best: usize = mimes.len };
        var offers: std.ArrayListUnmanaged(Offer) = .empty;
        var chosen: ?Offer = null;
        while (true) {
            const m = try w.next(5000) orelse return error.Timeout;
            defer w.used(m);
            if (m.object == sync_without_source) break;
            var a: Args = .{ .b = m.args };
            if (m.object == device and m.opcode == 0) {
                if (offers.items.len >= 64) return error.Protocol;
                offers.append(core.arena, .{ .id = try a.word() }) catch core.oom();
            } else if (m.object == device and m.opcode == @as(u16, if (w.primary) 3 else 1)) {
                const id = try a.word();
                chosen = null;
                for (offers.items) |o| if (o.id == id) {
                    chosen = o;
                };
            } else for (offers.items) |*o| {
                if (o.id != m.object or m.opcode != 0) continue;
                const t = try a.string();
                for (mimes, 0..) |x, i| if (std.ascii.eqlIgnoreCase(x, t)) {
                    o.best = @min(o.best, i);
                };
            }
        }
        const o = chosen orelse return error.Empty;
        if (o.best == mimes.len) return error.Empty;
        const p = try sys.pipe();
        defer sys.close(p[0]);
        {
            defer sys.close(p[1]);
            var r: Request = .init(o.id, 0);
            r.string(mimes[o.best]);
            try w.send(&r, p[1]);
        }
        var b: [65536]u8 = undefined;
        while (!sink.failed()) {
            var polls = [_]local.Poll{.{ .fd = p[0], .events = 1, .revents = 0 }};
            if (!try local.poll(&polls, 5000)) return error.Timeout;
            const n = try sys.read(p[0], &b);
            if (n == 0) return;
            sink.write(b[0..n], false);
        }
    }
};

fn get32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

/// Arguments of a message, whose lengths are checked.
const Args = struct {
    b: []const u8,

    fn word(a: *Args) error{Protocol}!u32 {
        if (a.b.len < 4) return error.Protocol;
        defer a.b = a.b[4..];
        return get32(a.b, 0);
    }
    fn string(a: *Args) error{Protocol}![]const u8 {
        const n: usize = try a.word();
        const space = std.mem.alignForward(usize, n, 4);
        if (n == 0 or space > a.b.len or a.b[n - 1] != 0) return error.Protocol;
        defer a.b = a.b[space..];
        return a.b[0 .. n - 1];
    }
};

const Request = struct {
    b: [256]u8 = undefined,
    n: usize = 8,
    opcode: u16,

    fn init(object: u32, opcode: u16) Request {
        var r: Request = .{ .opcode = opcode };
        std.mem.writeInt(u32, r.b[0..4], object, .little);
        return r;
    }
    fn word(r: *Request, v: u32) void {
        std.mem.writeInt(u32, r.b[r.n..][0..4], v, .little);
        r.n += 4;
    }
    fn string(r: *Request, s: []const u8) void {
        r.word(@intCast(s.len + 1));
        @memcpy(r.b[r.n..][0..s.len], s);
        r.n += s.len;
        r.b[r.n] = 0;
        r.n += 1;
        while (r.n % 4 != 0) : (r.n += 1) r.b[r.n] = 0;
    }
};

test "arguments of a message" {
    // wl_registry.global: 1, "wl_seat", version 7, as wayland-debug shows its bytes.
    var a: Args = .{ .b = "\x01\x00\x00\x00\x08\x00\x00\x00wl_seat\x00\x07\x00\x00\x00" };
    try std.testing.expectEqual(1, try a.word());
    try std.testing.expectEqualStrings("wl_seat", try a.string());
    try std.testing.expectEqual(7, try a.word());
    try std.testing.expectError(error.Protocol, a.word());
    for ([_][]const u8{ "\x00\x00\x00\x00", "\xff\xff\xff\xffabc\x00", "\x04\x00\x00\x00abcd", "\x05\x00\x00\x00abc\x00" }) |x| {
        a = .{ .b = x };
        try std.testing.expectError(error.Protocol, a.string());
    }
}
