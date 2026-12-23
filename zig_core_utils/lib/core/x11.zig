//! The selections of X11, spoken directly to the server.
//!
//! X11 keeps no copy: the owner of a selection answers everyone who asks for it. So a
//! copy leaves a process behind, until something else is copied. Lengths and window
//! numbers in what the server passes on come from other programs and are not trusted.

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");
const local = @import("local.zig");

pub const Error = sys.Error || error{ NoDisplay, Refused, Protocol, Closed, Timeout, Empty };

const Atom = u32;
/// Atoms with fixed numbers.
const atom_atom = 4;
const integer_atom = 19;
const string_atom = 31;
const primary_atom = 1;

const structure_mask = 1 << 17;
const property_change_mask = 1 << 22;
/// Bytes of a selection to hand over at once; more goes in pieces.
const piece = 65536;

pub const Display = struct {
    fd: sys.fd_t,
    root: u32 = 0,
    window: u32 = 0,
    seq: u16 = 0,
    /// Data received and not yet used.
    buf: std.ArrayListUnmanaged(u8) = .empty,
    /// Events that came while a reply was awaited.
    events: std.ArrayListUnmanaged([32]u8) = .empty,
    clipboard: Atom = 0,
    targets: Atom = 0,
    utf8: Atom = 0,
    text: Atom = 0,
    mime: Atom = 0,
    mime_utf8: Atom = 0,
    incr: Atom = 0,
    timestamp: Atom = 0,
    property: Atom = 0,

    // ── Connection ──────────────────────────────────────────────────────────

    pub fn open() Error!Display {
        const name = core.getenv("DISPLAY") orelse return error.NoDisplay;
        const colon = std.mem.lastIndexOfScalar(u8, name, ':') orelse return error.NoDisplay;
        const host = name[0..colon];
        const digits = std.mem.sliceTo(name[colon + 1 ..], '.');
        const number = std.fmt.parseInt(u16, digits, 10) catch return error.NoDisplay;
        var b: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&b, "/tmp/.X11-unix/X{d}", .{number}) catch unreachable;
        const fd = if (host.len == 0 or std.mem.eql(u8, host, "unix"))
            local.connect(path, false) catch try local.connect(path, true)
        else if (std.mem.eql(u8, host, "localhost") or std.mem.eql(u8, host, "127.0.0.1"))
            // That of ssh. Any other host would get the data without encryption.
            try local.connectPort(std.math.add(u16, 6000, number) catch return error.NoDisplay)
        else
            return error.NoDisplay;
        var d: Display = .{ .fd = fd };
        errdefer sys.close(fd);
        try d.greet(digits);
        try d.prepare();
        return d;
    }

    fn greet(d: *Display, number: []const u8) Error!void {
        const cookie = findCookie(number);
        const method = "MIT-MAGIC-COOKIE-1";
        var r: Request = .{};
        r.byte('l');
        r.byte(0);
        r.half(11);
        r.half(0);
        r.half(if (cookie == null) 0 else method.len);
        r.half(if (cookie) |c| @intCast(c.len) else 0);
        r.half(0);
        if (cookie) |c| {
            r.padded(method);
            r.padded(c);
        }
        try local.send(d.fd, r.items(), null);
        try d.need(8);
        const n = 8 + @as(usize, get16(d.buf.items, 6)) * 4;
        const status = d.buf.items[0];
        try d.need(n);
        const b = d.buf.items[0..n];
        if (status != 1) return error.Refused;
        if (n < 40) return error.Protocol;
        const base = get32(b, 12);
        const formats: usize = b[29];
        const at = 40 + std.mem.alignForward(usize, get16(b, 24), 4) + 8 * formats;
        if (b[28] == 0 or at + 40 > n) return error.Protocol;
        d.root = get32(b, at);
        d.window = base;
        d.drop(n);
    }

    fn prepare(d: *Display) Error!void {
        // A window that is never shown stands for this program.
        var r: Request = .{};
        r.start(1, 0);
        r.word(d.window);
        r.word(d.root);
        for ([_]u16{ 0, 0, 1, 1, 0, 2 }) |x| r.half(x);
        r.word(0);
        r.word(1 << 11);
        r.word(property_change_mask);
        try d.send(&r);
        d.clipboard = try d.intern("CLIPBOARD");
        d.targets = try d.intern("TARGETS");
        d.utf8 = try d.intern("UTF8_STRING");
        d.text = try d.intern("TEXT");
        d.mime = try d.intern("text/plain");
        d.mime_utf8 = try d.intern("text/plain;charset=utf-8");
        d.incr = try d.intern("INCR");
        d.timestamp = try d.intern("TIMESTAMP");
        d.property = try d.intern("ZCLIP_DATA");
    }

    fn need(d: *Display, n: usize) Error!void {
        while (d.buf.items.len < n) if (!try d.read(5000)) return error.Timeout;
    }

    fn read(d: *Display, ms: i32) Error!bool {
        var p = [_]local.Poll{.{ .fd = d.fd, .events = 1, .revents = 0 }};
        if (!try local.poll(&p, ms)) return false;
        d.buf.ensureUnusedCapacity(core.arena, 1 << 16) catch core.oom();
        const n = try sys.read(d.fd, d.buf.unusedCapacitySlice());
        if (n == 0) return error.Closed;
        d.buf.items.len += n;
        return true;
    }

    fn drop(d: *Display, n: usize) void {
        std.mem.copyForwards(u8, d.buf.items[0 .. d.buf.items.len - n], d.buf.items[n..]);
        d.buf.items.len -= n;
    }

    fn send(d: *Display, r: *Request) Error!void {
        const b = r.items();
        std.debug.assert(b.len % 4 == 0 and b.len / 4 < 65536);
        std.mem.writeInt(u16, b[2..4], @intCast(b.len / 4), .little);
        try local.send(d.fd, b, null);
        d.seq +%= 1;
    }

    /// The reply to the last request; events before it are kept.
    fn reply(d: *Display) Error![]const u8 {
        while (true) {
            try d.need(32);
            const kind = d.buf.items[0];
            const seq = get16(d.buf.items, 2);
            if (kind == 1) {
                const n = 32 + @as(usize, get32(d.buf.items, 4)) * 4;
                if (n > 1 << 24) return error.Protocol;
                try d.need(n);
                const b = core.dupe(d.buf.items[0..n]);
                d.drop(n);
                if (seq == d.seq) return b;
            } else {
                const e = d.buf.items[0..32].*;
                d.drop(32);
                if (kind == 0) {
                    if (seq == d.seq) return error.Protocol;
                } else d.events.append(core.arena, e) catch core.oom();
            }
        }
    }

    /// The next event, or null after so many milliseconds. Errors are passed over: they
    /// come from windows that went away.
    fn event(d: *Display, ms: i32) Error!?[32]u8 {
        if (d.events.items.len > 0) return d.events.orderedRemove(0);
        while (true) {
            while (d.buf.items.len < 32) if (!try d.read(ms)) return null;
            const e = d.buf.items[0..32].*;
            var n: usize = 32;
            if (e[0] == 1 or e[0] & 127 == 35) n += @as(usize, get32(&e, 4)) * 4;
            if (n > 1 << 24) return error.Protocol;
            try d.need(n);
            d.drop(n);
            if (e[0] > 1) return e;
        }
    }

    fn intern(d: *Display, name: []const u8) Error!Atom {
        var r: Request = .{};
        r.start(16, 0);
        r.half(@intCast(name.len));
        r.half(0);
        r.padded(name);
        try d.send(&r);
        return get32(try d.reply(), 8);
    }

    // ── Copying ─────────────────────────────────────────────────────────────

    /// Become the owner of a selection, or without one leave it empty.
    pub fn own(d: *Display, primary: bool, window: bool) Error!u32 {
        const selection: Atom = if (primary) primary_atom else d.clipboard;
        // The server's time, from the event of a change that changes nothing.
        try d.change(d.window, d.property, string_atom, 8, "", 2);
        const time = while (true) {
            const e = try d.event(5000) orelse return error.Timeout;
            if (e[0] & 127 == 28) break get32(&e, 12);
        };
        var r: Request = .{};
        r.start(22, 0);
        r.word(if (window) d.window else 0);
        r.word(selection);
        r.word(time);
        try d.send(&r);
        r = .{};
        r.start(23, 0);
        r.word(selection);
        try d.send(&r);
        if (get32(try d.reply(), 8) != @as(u32, if (window) d.window else 0)) return error.Refused;
        return time;
    }

    fn change(d: *Display, window: u32, property: Atom, kind: Atom, comptime bits: u8, data: []const u8, mode: u8) Error!void {
        var r: Request = .{};
        r.start(18, mode);
        r.word(window);
        r.word(property);
        r.word(kind);
        r.word(bits);
        r.word(@intCast(data.len / (bits / 8)));
        r.padded(data);
        try d.send(&r);
    }

    const Transfer = struct { window: u32, property: Atom, kind: Atom, rest: []const u8, last: bool = false };

    /// Answer requests for `data` until another program owns the selection.
    pub fn serve(d: *Display, data: []const u8, time: u32) Error!void {
        var transfers: std.ArrayListUnmanaged(Transfer) = .empty;
        var owner = true;
        while (owner or transfers.items.len > 0) {
            // One who stops asking in the middle is given up when nothing else happens.
            const e = try d.event(if (owner) -1 else 10000) orelse return;
            switch (e[0] & 127) {
                29 => owner = false,
                // One who asked has gone.
                17 => {
                    var i = transfers.items.len;
                    while (i > 0) {
                        i -= 1;
                        if (transfers.items[i].window == get32(&e, 8)) _ = transfers.swapRemove(i);
                    }
                },
                30 => try d.answer(&e, data, time, &transfers),
                28 => if (e[16] == 1) {
                    for (transfers.items, 0..) |*t, i| {
                        if (t.window != get32(&e, 4) or t.property != get32(&e, 8)) continue;
                        const n = @min(t.rest.len, piece);
                        try d.change(t.window, t.property, t.kind, 8, t.rest[0..n], 0);
                        t.rest = t.rest[n..];
                        // A piece without any bytes is the end.
                        if (n == 0) _ = transfers.swapRemove(i);
                        break;
                    }
                },
                else => {},
            }
        }
    }

    fn answer(d: *Display, e: *const [32]u8, data: []const u8, time: u32, transfers: *std.ArrayListUnmanaged(Transfer)) Error!void {
        const window = get32(e, 12);
        const target = get32(e, 20);
        // Old programs leave out the property.
        const property = if (get32(e, 24) == 0) target else get32(e, 24);
        var done = true;
        if (target == d.targets) {
            const list = [_]Atom{ d.targets, d.timestamp, d.utf8, d.mime_utf8, d.mime, d.text, string_atom };
            try d.change(window, property, atom_atom, 32, std.mem.sliceAsBytes(&list), 0);
        } else if (target == d.timestamp) {
            try d.change(window, property, integer_atom, 32, std.mem.asBytes(&time), 0);
        } else if (target == d.utf8 or target == d.mime_utf8 or target == d.mime or target == d.text or target == string_atom) {
            const kind = if (target == d.text) d.utf8 else target;
            if (data.len <= piece) {
                try d.change(window, property, kind, 8, data, 0);
            } else if (transfers.items.len < 256) {
                // Each deletion of the property asks for the next piece.
                var r: Request = .{};
                r.start(2, 0);
                r.word(window);
                r.word(1 << 11);
                r.word(property_change_mask | structure_mask);
                try d.send(&r);
                const size: u32 = @intCast(@min(data.len, std.math.maxInt(u32)));
                try d.change(window, property, d.incr, 32, std.mem.asBytes(&size), 0);
                transfers.append(core.arena, .{ .window = window, .property = property, .kind = kind, .rest = data }) catch core.oom();
            } else done = false;
        } else done = false;
        var r: Request = .{};
        r.start(25, 0);
        r.word(window);
        r.word(0);
        r.byte(31);
        r.byte(0);
        r.half(0);
        r.word(get32(e, 4));
        r.word(window);
        r.word(get32(e, 16));
        r.word(target);
        r.word(if (done) property else 0);
        r.word(0);
        r.word(0);
        try d.send(&r);
    }

    // ── Pasting ─────────────────────────────────────────────────────────────

    /// Write a selection to `sink`.
    pub fn paste(d: *Display, primary: bool, sink: anytype) Error!void {
        const selection: Atom = if (primary) primary_atom else d.clipboard;
        // Some programs answer any question, also with a picture; so first ask what
        // there is.
        var offered: Atoms = .{};
        const known = try d.convert(selection, d.targets) and try d.fetch(&offered, false, false) == atom_atom;
        for ([_]Atom{ d.utf8, d.mime_utf8, d.mime, string_atom }) |target| {
            if (known and !offered.has(target)) continue;
            if (try d.convert(selection, target)) return d.take(sink, target == string_atom);
        }
        return error.Empty;
    }

    /// Have the owner put a selection in the property; false if it cannot.
    fn convert(d: *Display, selection: Atom, target: Atom) Error!bool {
        var r: Request = .{};
        r.start(24, 0);
        r.word(d.window);
        r.word(selection);
        r.word(target);
        r.word(d.property);
        r.word(0);
        try d.send(&r);
        while (true) {
            const e = try d.event(5000) orelse return error.Timeout;
            if (e[0] & 127 != 31 or get32(&e, 12) != selection or get32(&e, 16) != target) continue;
            return get32(&e, 20) != 0;
        }
    }

    fn take(d: *Display, sink: anytype, latin1: bool) Error!void {
        // Changes of the property before now are not pieces.
        const kind = try d.fetch(sink, latin1, true);
        if (kind != d.incr) return;
        while (true) {
            const e = try d.event(5000) orelse return error.Timeout;
            if (e[0] & 127 != 28 or e[16] != 0 or get32(&e, 4) != d.window or get32(&e, 8) != d.property) continue;
            const before = sink.count;
            _ = try d.fetch(sink, latin1, false);
            if (sink.count == before or sink.failed()) return;
        }
    }

    /// Read the property and delete it; its type.
    fn fetch(d: *Display, sink: anytype, latin1: bool, first: bool) Error!Atom {
        var offset: u32 = 0;
        while (true) {
            var r: Request = .{};
            r.start(20, 1);
            r.word(d.window);
            r.word(d.property);
            r.word(0);
            r.word(offset);
            r.word(1 << 18);
            try d.send(&r);
            const b = try d.reply();
            const kind = get32(b, 8);
            if (first and kind == d.incr) return kind;
            const n: usize = get32(b, 16);
            if (b[1] == 0 or n == 0) return kind;
            // Atoms come in units of four bytes, text in single ones.
            const unit = @TypeOf(sink.*).unit;
            if (b[1] != 8 * unit or n > (b.len - 32) / unit) return error.Protocol;
            sink.write(b[32..][0 .. n * unit], latin1);
            // The server deletes it once nothing is left behind what was read.
            if (get32(b, 12) == 0 or sink.failed()) return kind;
            if (n * unit % 4 != 0) return error.Protocol;
            offset += @intCast(n * unit / 4);
        }
    }
};

/// The types that a selection is offered in; more than these are passed over.
const Atoms = struct {
    list: [256]Atom = undefined,
    n: usize = 0,

    pub const unit = 4;
    pub fn failed(_: *const Atoms) bool {
        return false;
    }
    pub fn write(a: *Atoms, b: []const u8, _: bool) void {
        var i: usize = 0;
        while (i + 4 <= b.len and a.n < a.list.len) : (i += 4) {
            a.list[a.n] = get32(b, i);
            a.n += 1;
        }
    }
    fn has(a: *const Atoms, x: Atom) bool {
        return std.mem.indexOfScalar(Atom, a.list[0..a.n], x) != null;
    }
};

fn get16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
}
fn get32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

const Request = struct {
    b: [piece + 64]u8 = undefined,
    n: usize = 0,

    fn items(r: *Request) []u8 {
        return r.b[0..r.n];
    }
    fn start(r: *Request, opcode: u8, detail: u8) void {
        r.byte(opcode);
        r.byte(detail);
        r.half(0);
    }
    fn byte(r: *Request, v: u8) void {
        r.b[r.n] = v;
        r.n += 1;
    }
    fn half(r: *Request, v: u16) void {
        std.mem.writeInt(u16, r.b[r.n..][0..2], v, .little);
        r.n += 2;
    }
    fn word(r: *Request, v: u32) void {
        std.mem.writeInt(u32, r.b[r.n..][0..4], v, .little);
        r.n += 4;
    }
    fn padded(r: *Request, s: []const u8) void {
        @memcpy(r.b[r.n..][0..s.len], s);
        r.n += s.len;
        while (r.n % 4 != 0) r.byte(0);
    }
};

/// The secret that the server asks for, from the file that the session keeps it in.
fn findCookie(number: []const u8) ?[]const u8 {
    const path = core.getenv("XAUTHORITY") orelse core.join(core.getenv("HOME") orelse return null, ".Xauthority");
    const b = core.input.readFile(path) catch return null;
    var host: []const u8 = "";
    if (sys.uname()) |un| host = core.dupe(un.nodename()) else |_| {}
    return cookieIn(b, host, number);
}

fn cookieIn(b: []const u8, host: []const u8, number: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i + 2 <= b.len) {
        const family = std.mem.readInt(u16, b[i..][0..2], .big);
        i += 2;
        var f: [4][]const u8 = undefined;
        for (&f) |*x| {
            if (i + 2 > b.len) return null;
            const n = std.mem.readInt(u16, b[i..][0..2], .big);
            i += 2;
            if (n > b.len - i) return null;
            x.* = b[i..][0..n];
            i += n;
        }
        const here = family == 0xffff or (family == 256 and std.mem.eql(u8, f[0], host));
        if (here and (f[1].len == 0 or std.mem.eql(u8, f[1], number)) and std.mem.eql(u8, f[2], "MIT-MAGIC-COOKIE-1") and f[3].len <= 256) return f[3];
    }
    return null;
}

test "the cookie of a display" {
    // As xauth writes them: family, address, number, method, secret.
    const b = "\x01\x00\x00\x04host\x00\x011\x00\x12MIT-MAGIC-COOKIE-1\x00\x04aaaa" ++
        "\xff\xff\x00\x00\x00\x012\x00\x12MIT-MAGIC-COOKIE-1\x00\x04bbbb";
    try std.testing.expectEqualStrings("aaaa", cookieIn(b, "host", "1").?);
    try std.testing.expectEqualStrings("bbbb", cookieIn(b, "host", "2").?);
    try std.testing.expectEqual(null, cookieIn(b, "other", "1"));
    for (0..b.len) |n| _ = cookieIn(b[0..n], "host", "2");
}
