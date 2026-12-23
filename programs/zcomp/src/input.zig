//! evdev records to the input the compositor acts on. One `Decoder` per device: it gathers a
//! packet up to its SYN_REPORT, then gives motion before the buttons and keys that came with
//! it. After SYN_DROPPED it ignores the rest of the packet and asks for the device's real key
//! state, so a release lost to an overflow does not leave a key held.

const std = @import("std");

/// `struct input_event` on 64-bit Linux: timeval, type, code, value.
pub const record_size = 24;

pub const ev_syn: u16 = 0;
pub const ev_key: u16 = 1;
pub const ev_rel: u16 = 2;
pub const ev_abs: u16 = 3;
pub const syn_report: u16 = 0;
pub const syn_dropped: u16 = 3;
pub const rel_x: u16 = 0;
pub const rel_y: u16 = 1;
pub const rel_hwheel: u16 = 6;
pub const rel_wheel: u16 = 8;
pub const abs_x: u16 = 0;
pub const abs_y: u16 = 1;

pub const btn_left: u16 = 0x110;
pub const key_count = 0x300;
/// The bitmap EVIOCGKEY fills, bit n for key code n.
pub const KeyBits = [key_count / 8]u8;

/// A set of key codes below `key_count`.
pub const KeySet = struct {
    bits: KeyBits = @splat(0),

    pub fn isSet(s: *const KeySet, code: u16) bool {
        return isDown(&s.bits, code);
    }
    pub fn set(s: *KeySet, code: u16, on: bool) void {
        setDown(&s.bits, code, on);
    }
    pub fn count(s: *const KeySet) usize {
        var n: usize = 0;
        for (s.bits) |b| n += @popCount(b);
        return n;
    }
};

pub const Event = union(enum) {
    /// Position as a fraction of the output, 16.16 fixed point, 0 up to but not including 1.
    motion_abs: struct { x: u32, y: u32 },
    motion_rel: struct { dx: i32, dy: i32 },
    /// Wheel clicks; positive is up (vertical) or right (horizontal), as evdev counts them.
    wheel: struct { vertical: i32, horizontal: i32 },
    /// A key or a button (`keymap.isButton`).
    key: struct { code: u16, pressed: bool },
};

pub const AbsRange = struct { min: i32 = 0, max: i32 = 0 };

pub const Decoder = struct {
    range_x: AbsRange = .{},
    range_y: AbsRange = .{},
    x: i32 = 0,
    y: i32 = 0,
    moved: bool = false,
    dx: i32 = 0,
    dy: i32 = 0,
    wheel_v: i32 = 0,
    wheel_h: i32 = 0,
    keys: [max_keys]Event = undefined,
    n_keys: usize = 0,
    down: KeyBits = @splat(0),
    /// Inside a packet that lost events.
    dropping: bool = false,
    /// Set at the end of such a packet: call `resync` with EVIOCGKEY's answer.
    needs_resync: bool = false,

    const max_keys = 32;
    /// The most events one record can produce.
    pub const max_out = max_keys + 3;

    /// Take one record; the events it completes go to `out`.
    pub fn feed(d: *Decoder, rec: *const [record_size]u8, out: *[max_out]Event) []const Event {
        const typ = std.mem.readInt(u16, rec[16..18], .little);
        const code = std.mem.readInt(u16, rec[18..20], .little);
        const value = std.mem.readInt(i32, rec[20..24], .little);
        if (typ == ev_syn) {
            if (code == syn_dropped) {
                d.dropping = true;
                return out[0..0];
            }
            if (code != syn_report) return out[0..0];
            if (d.dropping) {
                d.dropping = false;
                d.needs_resync = true;
                d.clearPacket();
                return out[0..0];
            }
            return d.flush(out);
        }
        if (d.dropping) return out[0..0];
        switch (typ) {
            ev_abs => switch (code) {
                abs_x => {
                    d.x = value;
                    d.moved = true;
                },
                abs_y => {
                    d.y = value;
                    d.moved = true;
                },
                else => {},
            },
            ev_rel => switch (code) {
                rel_x => d.dx +|= value,
                rel_y => d.dy +|= value,
                rel_wheel => d.wheel_v +|= value,
                rel_hwheel => d.wheel_h +|= value,
                else => {},
            },
            // Value 2 is a repeat; zcomp makes its own.
            ev_key => if (value == 0 or value == 1) return d.keyEvent(code, value == 1, out),
            else => {},
        }
        return out[0..0];
    }

    fn keyEvent(d: *Decoder, code: u16, pressed: bool, out: *[max_out]Event) []const Event {
        if (code >= key_count or isDown(&d.down, code) == pressed) return out[0..0];
        setDown(&d.down, code, pressed);
        d.keys[d.n_keys] = .{ .key = .{ .code = code, .pressed = pressed } };
        d.n_keys += 1;
        return if (d.n_keys == max_keys) d.flush(out) else out[0..0];
    }

    fn clearPacket(d: *Decoder) void {
        d.moved = false;
        d.dx = 0;
        d.dy = 0;
        d.wheel_v = 0;
        d.wheel_h = 0;
        // Presses and releases gathered before the drop are in `down` already; `resync`
        // compares with the state before them.
        while (d.n_keys > 0) {
            d.n_keys -= 1;
            const k = d.keys[d.n_keys].key;
            setDown(&d.down, k.code, !k.pressed);
        }
    }

    fn flush(d: *Decoder, out: *[max_out]Event) []const Event {
        var n: usize = 0;
        if (d.moved) {
            out[n] = .{ .motion_abs = .{ .x = fraction(d.x, d.range_x), .y = fraction(d.y, d.range_y) } };
            n += 1;
        }
        if (d.dx != 0 or d.dy != 0) {
            out[n] = .{ .motion_rel = .{ .dx = d.dx, .dy = d.dy } };
            n += 1;
        }
        if (d.wheel_v != 0 or d.wheel_h != 0) {
            out[n] = .{ .wheel = .{ .vertical = d.wheel_v, .horizontal = d.wheel_h } };
            n += 1;
        }
        @memcpy(out[n..][0..d.n_keys], d.keys[0..d.n_keys]);
        n += d.n_keys;
        d.n_keys = 0;
        d.clearPacket();
        return out[0..n];
    }

    /// The next change needed to match the device's real key state, or null when they agree.
    /// All zeros (a device that went away) releases everything it held.
    pub fn resync(d: *Decoder, now: *const KeyBits) ?Event {
        d.needs_resync = false;
        for (&d.down, now, 0..) |*have, want, i| {
            const diff = have.* ^ want;
            if (diff == 0) continue;
            const b: u3 = @intCast(@ctz(diff));
            const code: u16 = @intCast(i * 8 + b);
            const pressed = want >> b & 1 == 1;
            setDown(&d.down, code, pressed);
            return .{ .key = .{ .code = code, .pressed = pressed } };
        }
        return null;
    }
};

fn isDown(bits: *const KeyBits, code: u16) bool {
    return bits[code / 8] >> @intCast(code % 8) & 1 == 1;
}

fn setDown(bits: *KeyBits, code: u16, pressed: bool) void {
    const m = @as(u8, 1) << @intCast(code % 8);
    if (pressed) bits[code / 8] |= m else bits[code / 8] &= ~m;
}

/// Where `v` lies in its range, 16.16; a range with no extent gives 0.
fn fraction(v: i32, r: AbsRange) u32 {
    if (r.max <= r.min) return 0;
    const span = @as(i64, r.max) - r.min + 1;
    const off = @as(i64, std.math.clamp(v, r.min, r.max)) - r.min;
    return @intCast(@divFloor(off << 16, span));
}

const testing = std.testing;

pub fn record(typ: u16, code: u16, value: i32) [record_size]u8 {
    var r: [record_size]u8 = @splat(0);
    std.mem.writeInt(u16, r[16..18], typ, .little);
    std.mem.writeInt(u16, r[18..20], code, .little);
    std.mem.writeInt(i32, r[20..24], value, .little);
    return r;
}

const Feed = struct {
    d: Decoder = .{ .range_x = .{ .max = 32767 }, .range_y = .{ .max = 32767 } },
    got: [64]Event = undefined,
    n: usize = 0,

    fn put(f: *Feed, typ: u16, code: u16, value: i32) void {
        var out: [Decoder.max_out]Event = undefined;
        for (f.d.feed(&record(typ, code, value), &out)) |e| {
            f.got[f.n] = e;
            f.n += 1;
        }
    }
    fn syn(f: *Feed) void {
        f.put(ev_syn, syn_report, 0);
    }
};

test "the record layout is Linux's struct input_event" {
    // The host's C ABI for { long, long, u16, u16, s32 } puts the fields where `feed` reads.
    const E = extern struct { sec: i64, usec: i64, type: u16, code: u16, value: i32 };
    try testing.expectEqual(record_size, @sizeOf(E));
    try testing.expectEqual(16, @offsetOf(E, "type"));
    try testing.expectEqual(18, @offsetOf(E, "code"));
    try testing.expectEqual(20, @offsetOf(E, "value"));
}

test "nothing comes out before SYN_REPORT, and motion comes before the button" {
    var f: Feed = .{};
    f.put(ev_key, btn_left, 1);
    f.put(ev_abs, abs_x, 16384);
    f.put(ev_abs, abs_y, 0);
    try testing.expectEqual(@as(usize, 0), f.n);
    f.syn();
    try testing.expectEqual(@as(usize, 2), f.n);
    try testing.expectEqual(@as(u32, 1 << 15), f.got[0].motion_abs.x);
    try testing.expectEqual(btn_left, f.got[1].key.code);
}

test "relative motion and wheels add up over a packet" {
    var f: Feed = .{};
    f.put(ev_rel, rel_x, 3);
    f.put(ev_rel, rel_x, -5);
    f.put(ev_rel, rel_y, 2);
    f.put(ev_rel, rel_wheel, -1);
    f.syn();
    try testing.expectEqual(Event{ .motion_rel = .{ .dx = -2, .dy = 2 } }, f.got[0]);
    try testing.expectEqual(Event{ .wheel = .{ .vertical = -1, .horizontal = 0 } }, f.got[1]);
    f.syn();
    try testing.expectEqual(@as(usize, 2), f.n);
}

test "device repeats, repeated states and codes out of range are ignored" {
    var f: Feed = .{};
    f.put(ev_key, 30, 1);
    f.put(ev_key, 30, 2);
    f.put(ev_key, 30, 1);
    f.put(ev_key, 0xffff, 1);
    f.put(ev_key, 31, 0);
    f.syn();
    try testing.expectEqual(@as(usize, 1), f.n);
}

test "SYN_DROPPED: the packet is discarded and the key state read back" {
    var f: Feed = .{};
    f.put(ev_key, 30, 1);
    f.syn();
    f.put(ev_key, 31, 1);
    f.put(ev_syn, syn_dropped, 0);
    f.put(ev_key, 32, 1);
    f.syn();
    try testing.expectEqual(@as(usize, 1), f.n);
    try testing.expect(f.d.needs_resync);
    // Really: 30 was released and 33 pressed while events were lost.
    var real: KeyBits = @splat(0);
    setDown(&real, 33, true);
    try testing.expectEqual(Event{ .key = .{ .code = 30, .pressed = false } }, f.d.resync(&real).?);
    try testing.expectEqual(Event{ .key = .{ .code = 33, .pressed = true } }, f.d.resync(&real).?);
    try testing.expectEqual(@as(?Event, null), f.d.resync(&real));
    try testing.expect(!f.d.needs_resync);
}

test "a packet with more keys than the buffer still delivers them all" {
    var f: Feed = .{};
    for (0..40) |i| f.put(ev_key, @intCast(i + 1), 1);
    f.syn();
    try testing.expectEqual(@as(usize, 40), f.n);
}

test "absolute positions span the output and hostile ranges are safe" {
    try testing.expectEqual(@as(u32, 0), fraction(0, .{ .max = 32767 }));
    try testing.expectEqual(@as(u32, 65534), fraction(32767, .{ .max = 32767 }));
    try testing.expectEqual(@as(u32, 0), fraction(-5, .{ .max = 32767 }));
    try testing.expectEqual(@as(u32, 0), fraction(7, .{}));
    const all = AbsRange{ .min = std.math.minInt(i32), .max = std.math.maxInt(i32) };
    try testing.expectEqual(@as(u32, 1 << 15), fraction(0, all));
    try testing.expectEqual(@as(u32, 65535), fraction(std.math.maxInt(i32), all));
}
