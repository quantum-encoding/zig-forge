//! Turning HID reports into key and pointer events, for any device whose report descriptor
//! describes a keyboard, a mouse, or an absolute pointer such as a tablet.

const std = @import("std");
const report = @import("hid_report.zig");

pub const page_keyboard: u32 = 0x07 << 16;
pub const page_led: u32 = 0x08 << 16;
pub const page_button: u32 = 0x09 << 16;
pub const page_consumer: u32 = 0x0c << 16;
const page_mask: u32 = 0xffff0000;

const app_pointer: u32 = 0x00010001;
const app_mouse: u32 = 0x00010002;
const usage_x: u32 = 0x00010030;
const usage_y: u32 = 0x00010031;
const usage_wheel: u32 = 0x00010038;
const usage_pan: u32 = 0x000c0238;
/// System Control: power down, sleep, wake.
const system_first: u32 = 0x00010081;
const system_last: u32 = 0x00010083;

pub const Info = struct {
    /// Names the interface in `Key.source` and `Pointer.source`.
    source: u8,
    device: u8,
    /// It can send letters, and not just the odd media key.
    keyboard: bool,
    pointer: bool,
};

/// What a descriptor promises, for `Info`.
pub fn describe(d: *const report.Descriptor) struct { keyboard: bool, pointer: bool } {
    var letters = false;
    var moves = false;
    for (d.fields) |f| {
        if (f.kind != .input) continue;
        const pointing = f.application == app_mouse or f.application == app_pointer;
        for (d.usages[f.usage_start..][0..f.usage_len]) |r| {
            letters = letters or (r.first <= page_keyboard | 0x04 and r.last >= page_keyboard | 0x1d);
            moves = moves or (pointing and f.flags.variable and r.first <= usage_x and r.last >= usage_x);
        }
    }
    return .{ .keyboard = letters, .pointer = moves };
}

pub const Key = struct {
    /// Which input interface; `Host.setLeds` takes it.
    source: u8,
    /// HID usage, page << 16 | id. Keyboard keys are page 7 (A is 0x70004); media keys page 0x0C.
    usage: u32,
    down: bool,
};

pub const Pointer = struct {
    source: u8,
    /// Bit 0 is the primary button.
    buttons: u32,
    dx: i32 = 0,
    dy: i32 = 0,
    wheel: i32 = 0,
    pan: i32 = 0,
    /// Set by a device that reports positions.
    absolute: ?Position = null,

    pub const Position = struct { x: i32, y: i32, min_x: i32, max_x: i32, min_y: i32, max_y: i32 };
};

pub const Leds = packed struct(u8) {
    num_lock: bool = false,
    caps_lock: bool = false,
    scroll_lock: bool = false,
    compose: bool = false,
    kana: bool = false,
    _: u3 = 0,
};

pub const Event = union(enum) { key: Key, pointer: Pointer };

pub const Sink = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, event: Event) void,
};

/// Elements in an array field; a keyboard's has 6, the largest seen a few dozen.
const max_array = 256;
/// Media and power keys held at once, beyond the keyboard page.
const max_extra = 8;

pub const Decoder = struct {
    source: u8 = 0,
    keys: std.StaticBitSet(256) = .empty,
    extra: [max_extra]u32 = @splat(0),
    buttons: u32 = 0,
    position: ?Pointer.Position = null,

    /// Reads one input report. Fields past the end of a short report are left as they were.
    pub fn feed(self: *Decoder, d: *const report.Descriptor, bytes: []const u8, sink: Sink) void {
        var id: u8 = 0;
        var bits = bytes;
        if (d.numbered) {
            if (bytes.len == 0) return;
            id = bytes[0];
            bits = bytes[1..];
        }
        var keys = self.keys;
        var extra = self.extra;
        var p: Pointer = .{ .source = self.source, .buttons = self.buttons };
        var pos = self.position orelse Pointer.Position{ .x = 0, .y = 0, .min_x = 0, .max_x = 0, .min_y = 0, .max_y = 0 };
        var absolute = false;

        // Arrays first. A keyboard's key array often claims usages 0..FF, modifiers included,
        // and never lists them; their own bits, read after it, have the last word.
        for (d.fields) |f| {
            if (f.kind == .input and f.report_id == id and !f.flags.variable) array(d, f, bits, &keys, &extra);
        }
        for (d.fields) |f| {
            if (f.kind != .input or f.report_id != id or !f.flags.variable) continue;
            const pointer = f.application == app_mouse or f.application == app_pointer;
            var usages = d.walk(f);
            var i: u16 = 0;
            while (i < f.count) : (i += 1) {
                const v = f.value(bits, i) orelse break;
                const u = usages.next() orelse break;
                if (u & page_mask == page_keyboard) {
                    if (u & 0xffff >= 0x04 and u & 0xffff <= 0xff) keys.setValue(u & 0xff, v != 0);
                } else if (pointer and u & page_mask == page_button) {
                    const n = u & 0xffff;
                    if (n >= 1 and n <= 32) {
                        const m = @as(u32, 1) << @intCast(n - 1);
                        if (v != 0) p.buttons |= m else p.buttons &= ~m;
                    }
                } else if (pointer and (u == usage_x or u == usage_y)) {
                    // The device's logical range bounds a value; outside it means "no data"
                    // (§5.10 null values) or a broken device.
                    if (v < f.logical_min or v > f.logical_max) continue;
                    const c: i32 = @intCast(v);
                    if (f.flags.relative) {
                        if (u == usage_x) p.dx +|= c else p.dy +|= c;
                    } else {
                        absolute = true;
                        if (u == usage_x) {
                            pos.x = c;
                            pos.min_x = f.logical_min;
                            pos.max_x = f.logical_max;
                        } else {
                            pos.y = c;
                            pos.min_y = f.logical_min;
                            pos.max_y = f.logical_max;
                        }
                    }
                } else if (pointer and f.flags.relative and u == usage_wheel) {
                    p.wheel +|= clamp(v);
                } else if (pointer and f.flags.relative and u == usage_pan) {
                    p.pan +|= clamp(v);
                } else if (isExtra(u) and !f.flags.relative and f.logical_max == 1) {
                    setExtra(&extra, u, v != 0);
                }
            }
        }

        self.emitKeys(keys, extra, sink);
        const moved = p.dx != 0 or p.dy != 0 or p.wheel != 0 or p.pan != 0 or p.buttons != self.buttons or
            (absolute and !std.meta.eql(self.position, pos));
        self.buttons = p.buttons;
        if (absolute) {
            self.position = pos;
            p.absolute = pos;
        }
        if (moved) sink.call(sink.ctx, .{ .pointer = p });
    }

    /// Lets go of everything, for a device that went away with keys held.
    pub fn releaseAll(self: *Decoder, sink: Sink) void {
        self.emitKeys(.empty, @splat(0), sink);
        if (self.buttons != 0) {
            self.buttons = 0;
            sink.call(sink.ctx, .{ .pointer = .{ .source = self.source, .buttons = 0, .absolute = self.position } });
        }
    }

    /// Releases before presses, modifiers before other keys pressed in the same report, so a
    /// consumer that tracks shift sees it in time.
    fn emitKeys(self: *Decoder, keys: std.StaticBitSet(256), extra: [max_extra]u32, sink: Sink) void {
        var up = self.keys.differenceWith(keys);
        var down = keys.differenceWith(self.keys);
        const old = self.extra;
        self.keys = keys;
        self.extra = extra;
        while (up.toggleFirstSet()) |k| self.key(page_keyboard | @as(u32, @intCast(k)), false, sink);
        for (old) |u| if (u != 0 and std.mem.indexOfScalar(u32, &extra, u) == null) self.key(u, false, sink);
        for (0xe0..0xe8) |k| if (down.isSet(k)) {
            down.unset(k);
            self.key(page_keyboard | @as(u32, @intCast(k)), true, sink);
        };
        while (down.toggleFirstSet()) |k| self.key(page_keyboard | @as(u32, @intCast(k)), true, sink);
        for (extra) |u| if (u != 0 and std.mem.indexOfScalar(u32, &old, u) == null) self.key(u, true, sink);
    }

    fn key(self: *Decoder, usage: u32, down: bool, sink: Sink) void {
        sink.call(sink.ctx, .{ .key = .{ .source = self.source, .usage = usage, .down = down } });
    }
};

fn clamp(v: i64) i32 {
    return @intCast(std.math.clamp(v, std.math.minInt(i32), std.math.maxInt(i32)));
}

fn isExtra(u: u32) bool {
    return (u & page_mask == page_consumer and u & 0xffff != 0) or (u >= system_first and u <= system_last);
}

fn setExtra(extra: *[max_extra]u32, u: u32, down: bool) void {
    if (std.mem.indexOfScalar(u32, extra, u)) |i| {
        if (!down) extra[i] = 0;
    } else if (down) {
        if (std.mem.indexOfScalar(u32, extra, 0)) |i| extra[i] = u;
    }
}

/// An array field lists what is pressed; what it could name but does not is released.
fn array(d: *const report.Descriptor, f: report.Field, bits: []const u8, keys: *std.StaticBitSet(256), extra: *[max_extra]u32) void {
    if (f.count > max_array) return;
    if (f.value(bits, f.count - 1) == null) return; // cut short: says nothing reliable
    var i: u16 = 0;
    // Usages 1..3 are ErrorRollOver, POSTFail and ErrorUndefined: too many keys are down to
    // tell which, so the last known state stands.
    while (i < f.count) : (i += 1) {
        const u = selected(d, f, f.value(bits, i).?) orelse continue;
        if (u & page_mask == page_keyboard and u & 0xffff >= 1 and u & 0xffff <= 3) return;
    }
    for (d.usages[f.usage_start..][0..f.usage_len]) |r| {
        if (r.first & page_mask == page_keyboard) {
            // As a range: a descriptor has room for hundreds of these, for every report.
            const first = r.first & 0xffff;
            if (first <= 0xff) keys.setRangeValue(.{ .start = first, .end = (@min(r.last, page_keyboard | 0xff) & 0xff) + 1 }, false);
        } else for (extra) |*e| {
            if (e.* >= r.first and e.* <= r.last) e.* = 0;
        }
    }
    i = 0;
    while (i < f.count) : (i += 1) {
        const u = selected(d, f, f.value(bits, i).?) orelse continue;
        if (u & page_mask == page_keyboard) {
            if (u & 0xffff >= 0x04 and u & 0xffff <= 0xff) keys.set(u & 0xff);
        } else if (isExtra(u)) setExtra(extra, u, true);
    }
}

fn selected(d: *const report.Descriptor, f: report.Field, v: i64) ?u32 {
    if (v < f.logical_min or v > f.logical_max) return null;
    return d.usage(f, @intCast(v - f.logical_min));
}

/// Builds the output report that sets the lock LEDs. Returns its bytes, id included, or null
/// when the device has no such LEDs or the report does not fit `out`.
pub fn ledReport(d: *const report.Descriptor, leds: Leds, out: []u8) ?struct { id: u8, bytes: []u8 } {
    const id = for (d.fields) |f| {
        if (f.kind == .output and f.flags.variable and f.usage_len > 0 and
            d.usages[f.usage_start].first & page_mask == page_led) break f.report_id;
    } else return null;
    const len = d.reportBytes(.output, id);
    if (len == 0 or len > out.len) return null;
    @memset(out[0..len], 0);
    if (d.numbered) out[0] = id;
    const bits = out[@intFromBool(d.numbered)..len];
    for (d.fields) |f| {
        if (f.kind != .output or f.report_id != id or !f.flags.variable) continue;
        var usages = d.walk(f);
        var i: u16 = 0;
        while (i < f.count and i < 256) : (i += 1) {
            const u = usages.next() orelse break;
            if (u <= page_led or u > page_led + 5) continue;
            const on = @as(u8, @bitCast(leds)) >> @intCast(u - page_led - 1) & 1;
            _ = report.setValue(f, bits, i, on);
        }
    }
    return .{ .id = id, .bytes = out[0..len] };
}
