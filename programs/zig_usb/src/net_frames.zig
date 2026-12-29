//! Ethernet over USB, the formats: CDC-ECM (CDC 1.2, ECM 1.2) and RNDIS (Microsoft's Remote NDIS).
//! Bytes in, bytes out; no state. What a device says is a claim: a frame that comes out of here
//! lies wholly in the message that carried it.

const std = @import("std");
const descriptor = @import("descriptor.zig");

/// Without the checksum. One VLAN tag fits.
pub const min_frame = 14;
pub const max_frame = 1518;

pub const Address = [6]u8;

/// The address of one card: no group, and not nothing.
pub fn cardAddress(bytes: []const u8) ?Address {
    if (bytes.len != 6 or bytes[0] & 1 != 0) return null;
    if (std.mem.allEqual(u8, bytes, 0)) return null;
    return bytes[0..6].*;
}

/// ECM writes the address as text, in a string descriptor: twelve hexadecimal digits.
pub fn addressFromText(text: []const u8) ?Address {
    if (text.len != 12) return null;
    var a: Address = undefined;
    for (&a, 0..) |*b, i| {
        const high = std.fmt.charToDigit(text[2 * i], 16) catch return null;
        const low = std.fmt.charToDigit(text[2 * i + 1], 16) catch return null;
        b.* = high << 4 | low;
    }
    return cardAddress(&a);
}

/// A transfer ends with a short packet, so one that fills its last packet needs an empty one after it.
/// An endpoint without a packet size makes no pipe (enumeration.packetSizeAllowed); here it is only no crash.
pub fn needsEmptyPacket(length: usize, max_packet: u16) bool {
    return max_packet != 0 and length % max_packet == 0;
}

fn get32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

fn put32(b: []u8, at: usize, v: u32) void {
    std.mem.writeInt(u32, b[at..][0..4], v, .little);
}

pub const ecm = struct {
    pub const Filter = struct {
        pub const all_multicast: u16 = 1 << 1;
        pub const directed: u16 = 1 << 2;
        pub const broadcast: u16 = 1 << 3;
    };

    /// What the class descriptors behind the control interface say.
    pub const Function = struct {
        data_interface: u8,
        /// The string that holds the address.
        address_string: u8,

        const class_interface = 0x24;
        const sub_union = 6;
        const sub_ethernet = 15;

        /// Null: not a card this stack can use.
        pub fn parse(control: *const descriptor.Setting) ?Function {
            var data: ?u8 = null;
            var string: ?u8 = null;
            var it: descriptor.Iterator = .{ .bytes = control.body };
            while (it.next() catch return null) |raw| {
                const b = raw.bytes;
                if (raw.kind() != class_interface or b.len < 3) continue;
                switch (b[2]) {
                    sub_union => {
                        if (b.len < 5 or data != null) return null;
                        if (b[3] != control.interface.number or b[4] == b[3]) return null;
                        data = b[4];
                    },
                    sub_ethernet => {
                        if (b.len < 13 or string != null) return null;
                        // Less than a full frame would need a smaller MTU than Ethernet's.
                        if (std.mem.readInt(u16, b[8..10], .little) < 1514) return null;
                        string = b[3];
                    },
                    else => {},
                }
            }
            if (string == null or string.? == 0) return null;
            return .{ .data_interface = data orelse return null, .address_string = string.? };
        }
    };

    /// One transfer is one frame.
    pub fn frame(transfer: []const u8) ?[]const u8 {
        if (transfer.len < min_frame or transfer.len > max_frame) return null;
        return transfer;
    }

    pub const News = union(enum) {
        link: bool,
        /// Bits per second.
        speed: struct { down: u32, up: u32 },
    };

    /// What came over the interrupt endpoint. Null: nothing this stack has a use for.
    pub fn news(b: []const u8, control_interface: u8) ?News {
        if (b.len < 8 or b[0] != 0xa1) return null;
        if (std.mem.readInt(u16, b[4..6], .little) != control_interface) return null;
        switch (b[1]) {
            0x00 => return .{ .link = std.mem.readInt(u16, b[2..4], .little) != 0 },
            0x2a => {
                if (b.len < 16 or std.mem.readInt(u16, b[6..8], .little) != 8) return null;
                return .{ .speed = .{ .down = get32(b, 8), .up = get32(b, 12) } };
            },
            else => return null,
        }
    }
};

pub const rndis = struct {
    /// Before each frame.
    pub const header_len = 44;
    /// The longest question this stack asks.
    pub const max_question = 32;

    const Kind = struct {
        const packet = 1;
        const initialize = 2;
        const halt = 3;
        const query = 4;
        const set = 5;
        const status = 7;
        const keepalive = 8;
        const done = 0x8000_0000;
    };

    pub const Oid = struct {
        /// In units of 100 bits per second.
        pub const link_speed: u32 = 0x0001_0107;
        pub const packet_filter: u32 = 0x0001_010e;
        /// 0: connected.
        pub const media_status: u32 = 0x0001_0114;
        pub const permanent_address: u32 = 0x0101_0101;
        pub const current_address: u32 = 0x0101_0102;
    };

    pub const Filter = struct {
        pub const directed: u32 = 1 << 0;
        pub const all_multicast: u32 = 1 << 2;
        pub const broadcast: u32 = 1 << 3;
    };

    const Buffer = *[max_question]u8;

    fn message(b: Buffer, kind: u32, len: u32, id: u32) []u8 {
        @memset(b, 0);
        put32(b, 0, kind);
        put32(b, 4, len);
        put32(b, 8, id);
        return b[0..len];
    }

    /// `max_transfer`: the most the device may send at once.
    pub fn initialize(b: Buffer, id: u32, max_transfer: u32) []const u8 {
        const m = message(b, Kind.initialize, 24, id);
        put32(m, 12, 1); // version 1.0
        put32(m, 20, max_transfer);
        return m;
    }

    pub fn halt(b: Buffer, id: u32) []const u8 {
        return message(b, Kind.halt, 12, id);
    }

    pub fn query(b: Buffer, id: u32, oid: u32) []const u8 {
        const m = message(b, Kind.query, 28, id);
        put32(m, 12, oid);
        return m;
    }

    pub fn set(b: Buffer, id: u32, oid: u32, value: u32) []const u8 {
        const m = message(b, Kind.set, 32, id);
        put32(m, 12, oid);
        put32(m, 16, 4);
        put32(m, 20, 20); // counted from the id
        put32(m, 28, value);
        return m;
    }

    pub fn keepalive(b: Buffer, id: u32) []const u8 {
        return message(b, Kind.keepalive, 12, id);
    }

    /// Some devices ask, too, and stop if they hear nothing.
    pub fn keepaliveAnswer(b: Buffer, id: u32) []const u8 {
        return message(b, Kind.keepalive | Kind.done, 16, id);
    }

    pub const Answer = union(enum) {
        initialized: struct {
            id: u32,
            /// The most the device takes in one transfer.
            max_transfer: u32,
        },
        /// `value` lies in the bytes given.
        value: struct { id: u32, value: []const u8 },
        set: struct { id: u32 },
        alive: struct { id: u32 },
        /// The device has understood and says no.
        refused: struct { id: u32, status: u32 },
        asks_alive: struct { id: u32 },
        link: bool,
        /// A message in order, and of no use here.
        other,
    };

    /// One answer from the control pipe. Null: not one that holds together.
    pub fn answer(bytes: []const u8) ?Answer {
        if (bytes.len < 12) return null;
        const len = get32(bytes, 4);
        if (len < 12 or len > bytes.len) return null;
        const b = bytes[0..len];
        const kind = get32(b, 0);
        const id = get32(b, 8);
        switch (kind) {
            Kind.keepalive => return .{ .asks_alive = .{ .id = id } },
            Kind.status => return switch (id) { // the status stands where others have the id
                0x4001_000b => .{ .link = true },
                0x4001_000c => .{ .link = false },
                else => .other,
            },
            Kind.done | Kind.initialize, Kind.done | Kind.query, Kind.done | Kind.set, Kind.done | Kind.keepalive => {},
            else => return .other,
        }
        if (len < 16) return null;
        const status = get32(b, 12);
        if (status != 0) return .{ .refused = .{ .id = id, .status = status } };
        switch (kind) {
            Kind.done | Kind.initialize => {
                if (len < 44) return null;
                // Version 1, and Ethernet.
                if (get32(b, 16) != 1 or get32(b, 28) != 0) return null;
                const max = get32(b, 36);
                if (max < header_len + 1514) return null;
                return .{ .initialized = .{ .id = id, .max_transfer = max } };
            },
            Kind.done | Kind.query => {
                if (len < 24) return null;
                const n: u64 = get32(b, 16);
                if (n == 0) return .{ .value = .{ .id = id, .value = &.{} } };
                const from = @as(u64, 8) + get32(b, 20);
                if (from < 24 or from + n > len) return null;
                return .{ .value = .{ .id = id, .value = b[@intCast(from)..][0..@intCast(n)] } };
            },
            Kind.done | Kind.set => return .{ .set = .{ .id = id } },
            else => return .{ .alive = .{ .id = id } },
        }
    }

    /// What goes before a frame of `length` bytes.
    pub fn header(length: u32) [header_len]u8 {
        var h: [header_len]u8 = @splat(0);
        put32(&h, 0, Kind.packet);
        put32(&h, 4, header_len + length);
        put32(&h, 8, header_len - 8); // counted from this field
        put32(&h, 12, length);
        return h;
    }

    pub fn packetLen(length: usize, max_packet: u16) usize {
        return header_len + length + @intFromBool(needsEmptyPacket(header_len + length, max_packet));
    }

    /// Makes a transfer of `frame` in `out`, and says how long it is. One that would fill its last
    /// packet gets a byte more, inside the message: no empty packet has to end it.
    pub fn packet(out: []u8, frame: []const u8, max_packet: u16) usize {
        const len = header_len + frame.len;
        std.debug.assert(packetLen(frame.len, max_packet) <= out.len);
        out[0..header_len].* = header(@intCast(frame.len));
        @memcpy(out[header_len..len], frame);
        if (!needsEmptyPacket(len, max_packet)) return len;
        put32(out, 4, @intCast(len + 1));
        out[len] = 0;
        return len + 1;
    }

    /// Whether an interface with this class, subclass and protocol is controlled this way: there never
    /// was one number for it. The last is what vendors' modems say too; those refuse the first question.
    pub fn is(class: u8, subclass: u8, protocol: u8) bool {
        return switch (class) {
            0xe0 => subclass == 1 and protocol == 3,
            0xef => subclass == 4 and protocol == 1,
            2 => subclass == 2 and protocol == 0xff,
            else => false,
        };
    }

    /// The interface that carries the frames: the one the control interface names, or else the next.
    pub fn dataInterface(control: *const descriptor.Setting) ?u8 {
        var it: descriptor.Iterator = .{ .bytes = control.body };
        while (it.next() catch return null) |raw| {
            const b = raw.bytes;
            if (raw.kind() != 0x24 or b.len < 5 or b[2] != 6) continue;
            return if (b[3] == control.interface.number and b[4] != b[3]) b[4] else null;
        }
        return std.math.add(u8, control.interface.number, 1) catch null;
    }

    /// The frames of one transfer. Each step takes a header's length at least, so it ends.
    pub const Frames = struct {
        rest: []const u8,
        /// What was no frame. After a message whose own length cannot be right nothing is read any more.
        refused: u32 = 0,

        pub fn next(f: *Frames) ?[]const u8 {
            while (f.rest.len >= header_len) {
                const b = f.rest;
                const len = get32(b, 4);
                if (get32(b, 0) != Kind.packet or len < header_len or len > b.len) {
                    f.rest = &.{};
                    f.refused += 1;
                    return null;
                }
                f.rest = b[len..];
                const from = @as(u64, 8) + get32(b, 8);
                const n: u64 = get32(b, 12);
                if (from >= header_len and from + n <= len and n >= min_frame and n <= max_frame)
                    return b[@intCast(from)..][0..@intCast(n)];
                f.refused += 1;
            }
            // Less than a header: what some devices fill the last packet with.
            return null;
        }
    };
};
