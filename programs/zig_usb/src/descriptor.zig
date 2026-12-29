//! USB descriptors (USB 2.0 §9.6, USB 3.2 §9.6, HID 1.11 §6.2.1, hub class §11.23 / §10.15).
//!
//! Every byte here was chosen by the device. Nothing is cast onto a struct: each field is read
//! through a bounds check, each length is compared with the bytes that arrived, and a
//! configuration whose structure does not hold together is refused whole.

const std = @import("std");

pub const Type = struct {
    pub const device: u8 = 1;
    pub const configuration: u8 = 2;
    pub const string: u8 = 3;
    pub const interface: u8 = 4;
    pub const endpoint: u8 = 5;
    pub const device_qualifier: u8 = 6;
    pub const interface_association: u8 = 11;
    pub const bos: u8 = 15;
    pub const device_capability: u8 = 16;
    pub const hid: u8 = 0x21;
    pub const hid_report: u8 = 0x22;
    pub const hub: u8 = 0x29;
    pub const hub_superspeed: u8 = 0x2a;
    pub const ss_endpoint_companion: u8 = 0x30;
};

pub const Class = struct {
    pub const per_interface: u8 = 0;
    pub const communications: u8 = 2;
    pub const hid: u8 = 3;
    pub const mass_storage: u8 = 8;
    pub const hub: u8 = 9;
    pub const cdc_data: u8 = 10;
};

pub const Error = error{
    /// Fewer bytes than the descriptor needs, or a descriptor running past its container.
    Truncated,
    /// bLength is below the two header bytes or below the type's fixed size.
    BadLength,
    /// The first descriptor is not the type that was asked for.
    WrongType,
    /// A field holds a value the specification forbids.
    BadValue,
    /// An endpoint with no interface, more endpoints or interfaces than declared, and so on.
    BadStructure,
};

fn le16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
}

fn le32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

/// One descriptor, header included. `bytes.len` equals its bLength and is at least 2.
pub const Raw = struct {
    bytes: []const u8,

    pub fn kind(self: Raw) u8 {
        return self.bytes[1];
    }
};

/// Walks a run of descriptors. Each step consumes at least two bytes, so it always ends.
pub const Iterator = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn next(self: *Iterator) Error!?Raw {
        const rest = self.bytes[self.pos..];
        if (rest.len == 0) return null;
        if (rest.len < 2) return error.Truncated;
        const len: usize = rest[0];
        if (len < 2) return error.BadLength;
        if (len > rest.len) return error.Truncated;
        self.pos += len;
        return .{ .bytes = rest[0..len] };
    }
};

fn header(bytes: []const u8, kind: u8, min: usize) Error![]const u8 {
    if (bytes.len < 2) return error.Truncated;
    if (bytes[1] != kind) return error.WrongType;
    const len: usize = bytes[0];
    if (len < min) return error.BadLength;
    if (len > bytes.len) return error.Truncated;
    return bytes[0..len];
}

pub const Device = struct {
    usb_version: u16,
    class: u8,
    subclass: u8,
    protocol: u8,
    /// As sent: bytes for USB 2, an exponent (2^n) for USB 3. See `maxPacket0`.
    max_packet0_raw: u8,
    vendor: u16,
    product: u16,
    device_version: u16,
    manufacturer_string: u8,
    product_string: u8,
    serial_string: u8,
    configurations: u8,

    pub const size = 18;

    pub fn parse(bytes: []const u8) Error!Device {
        const b = try header(bytes, Type.device, size);
        const d: Device = .{
            .usb_version = le16(b, 2),
            .class = b[4],
            .subclass = b[5],
            .protocol = b[6],
            .max_packet0_raw = b[7],
            .vendor = le16(b, 8),
            .product = le16(b, 10),
            .device_version = le16(b, 12),
            .manufacturer_string = b[14],
            .product_string = b[15],
            .serial_string = b[16],
            .configurations = b[17],
        };
        if (d.configurations == 0) return error.BadValue;
        return d;
    }
};

/// The size of endpoint 0's packets, from bMaxPacketSize0 as the bus speed reads it. This is
/// all a host learns from the first eight bytes, so it is checked before anything else.
pub fn maxPacket0(raw: u8, speed: @import("hcd.zig").Speed) Error!u16 {
    return switch (speed) {
        .low => if (raw == 8) 8 else error.BadValue,
        .full => switch (raw) {
            8, 16, 32, 64 => raw,
            else => error.BadValue,
        },
        .high => if (raw == 64) 64 else error.BadValue,
        .super, .super_plus => if (raw == 9) 512 else error.BadValue,
    };
}

pub const Direction = enum { out, in };
pub const TransferType = enum(u2) { control = 0, isochronous = 1, bulk = 2, interrupt = 3 };

pub const Endpoint = struct {
    /// Bit 7 is the direction, bits 3..0 the number (never 0).
    address: u8,
    attributes: u8,
    max_packet_raw: u16,
    interval: u8,
    /// From the SuperSpeed companion that follows the endpoint, when there is one.
    companion: ?Companion = null,

    pub const Companion = struct {
        max_burst: u8,
        attributes: u8,
        bytes_per_interval: u16,
    };

    pub const size = 7;

    pub fn parse(bytes: []const u8) Error!Endpoint {
        const b = try header(bytes, Type.endpoint, size);
        const e: Endpoint = .{
            .address = b[2],
            .attributes = b[3],
            .max_packet_raw = le16(b, 4),
            .interval = b[6],
        };
        if (e.address & 0x0f == 0 or e.address & 0x70 != 0) return error.BadValue;
        return e;
    }

    pub fn number(self: Endpoint) u4 {
        return @truncate(self.address);
    }

    pub fn direction(self: Endpoint) Direction {
        return if (self.address & 0x80 != 0) .in else .out;
    }

    pub fn transferType(self: Endpoint) TransferType {
        return std.enums.values(TransferType)[self.attributes & 3];
    }

    /// Packet size in bytes (bits 10..0).
    pub fn maxPacket(self: Endpoint) u16 {
        return self.max_packet_raw & 0x7ff;
    }

    /// Packets per microframe for a high-speed periodic endpoint (bits 12..11 plus one).
    pub fn transactions(self: Endpoint) u8 {
        return @as(u8, @intCast((self.max_packet_raw >> 11) & 3)) + 1;
    }
};

pub const Interface = struct {
    number: u8,
    alternate: u8,
    endpoint_count: u8,
    class: u8,
    subclass: u8,
    protocol: u8,
    string: u8,

    pub const size = 9;

    pub fn parse(bytes: []const u8) Error!Interface {
        const b = try header(bytes, Type.interface, size);
        return .{
            .number = b[2],
            .alternate = b[3],
            .endpoint_count = b[4],
            .class = b[5],
            .subclass = b[6],
            .protocol = b[7],
            .string = b[8],
        };
    }
};

/// The most endpoints one interface setting can name: 15 numbers, both directions.
pub const max_endpoints = 30;

/// One interface setting with what belongs to it.
pub const Setting = struct {
    interface: Interface,
    endpoints_buf: [max_endpoints]Endpoint = undefined,
    endpoints_len: u8 = 0,
    /// The class-specific descriptors between the interface and the next one (endpoints and
    /// companions included, so a walker must look at types).
    body: []const u8,

    pub fn endpoints(self: *const Setting) []const Endpoint {
        return self.endpoints_buf[0..self.endpoints_len];
    }

    pub fn find(self: *const Setting, dir: Direction, kind: TransferType) ?Endpoint {
        for (self.endpoints()) |e| {
            if (e.direction() == dir and e.transferType() == kind) return e;
        }
        return null;
    }

    /// The first class descriptor of `kind` in this setting.
    pub fn classDescriptor(self: *const Setting, kind: u8) ?[]const u8 {
        var it: Iterator = .{ .bytes = self.body };
        while (it.next() catch null) |raw| {
            if (raw.kind() == kind) return raw.bytes;
        }
        return null;
    }
};

pub const Configuration = struct {
    total_length: u16,
    interfaces: u8,
    value: u8,
    string: u8,
    attributes: u8,
    max_power_raw: u8,
    /// Everything after the configuration descriptor itself, `total_length` bytes in all.
    body: []const u8,

    pub const size = 9;

    /// The fixed nine bytes alone, to learn `total_length`.
    pub fn parseHeader(bytes: []const u8) Error!Configuration {
        const b = try header(bytes, Type.configuration, size);
        const c: Configuration = .{
            .total_length = le16(b, 2),
            .interfaces = b[4],
            .value = b[5],
            .string = b[6],
            .attributes = b[7],
            .max_power_raw = b[8],
            .body = &.{},
        };
        if (c.total_length < b.len) return error.BadLength;
        return c;
    }

    /// The whole tree, checked: every descriptor lies inside wTotalLength, every setting has
    /// exactly the endpoints it declares, no endpoint address repeats within a setting, and
    /// the number of distinct interfaces is the number declared.
    pub fn parse(bytes: []const u8) Error!Configuration {
        var c = try parseHeader(bytes);
        if (bytes.len < c.total_length) return error.Truncated;
        c.body = bytes[bytes[0]..c.total_length];
        var seen: std.StaticBitSet(256) = .empty;
        var it = c.settings();
        while (try it.next()) |s| seen.set(s.interface.number);
        if (seen.count() != c.interfaces) return error.BadStructure;
        return c;
    }

    pub fn settings(self: Configuration) SettingIterator {
        return .{ .it = .{ .bytes = self.body } };
    }
};

/// Yields each interface setting in order. Bounded by the bytes it walks.
pub const SettingIterator = struct {
    it: Iterator,

    pub fn next(self: *SettingIterator) Error!?Setting {
        // Anything before the interface (an association, an OTG descriptor) belongs to none.
        const head = while (try self.it.next()) |raw| {
            switch (raw.kind()) {
                Type.interface => break raw,
                Type.endpoint => return error.BadStructure,
                else => {},
            }
        } else return null;

        var s: Setting = .{ .interface = try Interface.parse(head.bytes), .body = undefined };
        const start = self.it.pos;
        var addresses: u32 = 0;
        var after_endpoint = false;
        while (true) {
            const before = self.it.pos;
            const raw = try self.it.next() orelse break;
            switch (raw.kind()) {
                Type.interface, Type.interface_association => {
                    self.it.pos = before;
                    break;
                },
                Type.endpoint => {
                    const e = try Endpoint.parse(raw.bytes);
                    if (s.endpoints_len == s.interface.endpoint_count or s.endpoints_len == max_endpoints)
                        return error.BadStructure;
                    const bit = @as(u32, 1) << (@as(u5, e.number()) | if (e.direction() == .in) @as(u5, 16) else 0);
                    if (addresses & bit != 0) return error.BadStructure;
                    addresses |= bit;
                    s.endpoints_buf[s.endpoints_len] = e;
                    s.endpoints_len += 1;
                    after_endpoint = true;
                    continue;
                },
                Type.ss_endpoint_companion => {
                    const b = try header(raw.bytes, Type.ss_endpoint_companion, 6);
                    if (!after_endpoint) return error.BadStructure;
                    if (b[2] > 15) return error.BadValue;
                    s.endpoints_buf[s.endpoints_len - 1].companion = .{
                        .max_burst = b[2],
                        .attributes = b[3],
                        .bytes_per_interval = le16(b, 4),
                    };
                },
                else => {},
            }
            // A companion speaks for the endpoint right before it (class descriptors for the
            // endpoint may sit in between; another interface may not).
            if (raw.kind() == Type.ss_endpoint_companion) after_endpoint = false;
        }
        s.body = self.it.bytes[start..self.it.pos];
        if (s.endpoints_len != s.interface.endpoint_count) return error.BadStructure;
        return s;
    }
};

/// The HID class descriptor: how long the report descriptor is.
pub const Hid = struct {
    version: u16,
    country: u8,
    report_length: u16,

    pub fn parse(bytes: []const u8) Error!Hid {
        const b = try header(bytes, Type.hid, 9);
        const count: usize = b[5];
        if (count == 0) return error.BadValue;
        if (6 + count * 3 > b.len) return error.Truncated;
        for (0..count) |i| {
            if (b[6 + i * 3] == Type.hid_report) {
                return .{ .version = le16(b, 2), .country = b[4], .report_length = le16(b, 7 + i * 3) };
            }
        }
        return error.BadStructure;
    }
};

pub const Hub = struct {
    ports: u8,
    characteristics: u16,
    /// From power-on to power-good, in milliseconds (at most 510).
    power_good_ms: u16,
    controller_current: u8,

    /// USB 2 hubs answer type 0x29, SuperSpeed hubs 0x2A. The removable-device bitmap that
    /// follows is not needed and not read; only its presence is implied by bLength.
    pub fn parse(bytes: []const u8, superspeed: bool) Error!Hub {
        const b = if (superspeed)
            try header(bytes, Type.hub_superspeed, 12)
        else
            try header(bytes, Type.hub, 7);
        if (b[2] == 0) return error.BadValue;
        if (superspeed and b[2] > 15) return error.BadValue;
        return .{
            .ports = b[2],
            .characteristics = le16(b, 3),
            .power_good_ms = @as(u16, b[5]) * 2,
            .controller_current = b[6],
        };
    }

    /// TT think time in units of 8 full-speed bit times, less one (USB 2.0 table 11-13).
    pub fn thinkTime(self: Hub) u2 {
        return @truncate(self.characteristics >> 5);
    }
};

/// The binary object store (USB 3.2 §9.6.2): a counted run of device capabilities.
pub const Bos = struct {
    count: u8,
    body: []const u8,

    pub fn parse(bytes: []const u8) Error!Bos {
        const b = try header(bytes, Type.bos, 5);
        const total = le16(b, 2);
        if (total < b.len) return error.BadLength;
        if (total > bytes.len) return error.Truncated;
        const bos: Bos = .{ .count = b[4], .body = bytes[b.len..total] };
        var n: usize = 0;
        var it: Iterator = .{ .bytes = bos.body };
        while (try it.next()) |raw| {
            if (raw.kind() != Type.device_capability) return error.WrongType;
            if (raw.bytes.len < 3) return error.BadLength;
            n += 1;
        }
        if (n != bos.count) return error.BadStructure;
        return bos;
    }

    pub fn capability(self: Bos, kind: u8) ?[]const u8 {
        var it: Iterator = .{ .bytes = self.body };
        while (it.next() catch null) |raw| if (raw.bytes[2] == kind) return raw.bytes;
        return null;
    }
};

/// The first language a device lists in string descriptor 0.
pub fn firstLanguage(bytes: []const u8) Error!u16 {
    const b = try header(bytes, Type.string, 4);
    return le16(b, 2);
}

/// A string descriptor as UTF-8, cut to what fits in `out` on a character boundary. Unpaired
/// surrogates become U+FFFD; control characters, invisible ones and those that turn the text
/// round become '?', so the text is safe to print.
pub fn stringToUtf8(bytes: []const u8, out: []u8) Error![]const u8 {
    const b = try header(bytes, Type.string, 2);
    if (b.len % 2 != 0) return error.BadLength;
    var n: usize = 0;
    var i: usize = 2;
    while (i < b.len) {
        const unit = le16(b, i);
        i += 2;
        var cp: u21 = unit;
        if (unit >= 0xd800 and unit < 0xdc00 and i < b.len) {
            const low = le16(b, i);
            if (low >= 0xdc00 and low < 0xe000) {
                cp = 0x10000 + (@as(u21, unit - 0xd800) << 10) + (low - 0xdc00);
                i += 2;
            }
        }
        if (cp >= 0xd800 and cp < 0xe000) cp = 0xfffd;
        switch (cp) {
            0...0x1f, 0x7f...0x9f, 0xad, 0x61c, 0x180e, 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff, 0xfff9...0xfffb, 0xe0000...0xe0fff => cp = '?',
            else => {},
        }
        var utf8: [4]u8 = undefined;
        // Cannot fail: surrogates were replaced and nothing above U+10FFFF can be built here.
        const len = std.unicode.utf8Encode(cp, &utf8) catch break;
        if (n + len > out.len) break;
        @memcpy(out[n..][0..len], utf8[0..len]);
        n += len;
    }
    return out[0..n];
}
