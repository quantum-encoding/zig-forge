//! CTAPHID (CTAP 2.1 section 11.2): messages in HID reports, and one channel to an
//! authenticator. No I/O: the caller writes the reports that `Packets` gives and hands every
//! report it reads to `Channel.receive`. It also keeps the time; see `Channel`.

const std = @import("std");

/// The size of the reports of every full-speed device, and the most `Channel` takes.
pub const max_report = 64;
pub const broadcast: u32 = 0xffff_ffff;

pub const Command = enum(u8) {
    ping = 0x01,
    msg = 0x03,
    lock = 0x04,
    init = 0x06,
    wink = 0x08,
    cbor = 0x10,
    cancel = 0x11,
    keepalive = 0x3b,
    @"error" = 0x3f,
    _,
};

/// The most a message can hold with reports of `report_size` bytes: 7609 with 64.
pub fn maxMessage(report_size: usize) usize {
    return report_size - 7 + 128 * (report_size - 5);
}

/// The reports of one message.
pub const Packets = struct {
    channel: u32,
    command: Command,
    payload: []const u8,
    size: u8,
    at: usize = 0,
    /// Null before the initialization packet.
    sequence: ?u8 = null,
    done: bool = false,

    /// The next report, filled up with zeros. Null at the end.
    pub fn next(p: *Packets, buffer: *[max_report]u8) ?[]const u8 {
        if (p.done) return null;
        const out = buffer[0..p.size];
        @memset(out, 0);
        std.mem.writeInt(u32, out[0..4], p.channel, .big);
        const head: usize = if (p.sequence) |s| head: {
            out[4] = s;
            p.sequence = s + 1;
            break :head 5;
        } else head: {
            out[4] = 0x80 | @intFromEnum(p.command);
            std.mem.writeInt(u16, out[5..7], @intCast(p.payload.len), .big);
            p.sequence = 0;
            break :head 7;
        };
        const n = @min(p.payload.len - p.at, out.len - head);
        @memcpy(out[head..][0..n], p.payload[p.at..][0..n]);
        p.at += n;
        p.done = p.at == p.payload.len;
        return out;
    }
};

pub const Capabilities = packed struct(u8) {
    wink: bool = false,
    reserved1: bool = false,
    /// It speaks CTAP2.
    cbor: bool = false,
    /// It does not speak U2F.
    no_msg: bool = false,
    reserved2: u4 = 0,
};

pub const KeepAlive = enum(u8) {
    processing = 1,
    /// It waits for the user to touch it.
    user_presence_needed = 2,
    _,
};

/// Why a message was refused by the transport, not by the authenticator behind it.
pub const Refusal = enum(u8) {
    invalid_command = 0x01,
    invalid_parameter = 0x02,
    invalid_length = 0x03,
    invalid_sequence = 0x04,
    timeout = 0x05,
    /// Another program is using it: try again after a short delay.
    channel_busy = 0x06,
    lock_required = 0x0a,
    invalid_channel = 0x0b,
    other = 0x7f,
    _,
};

/// One channel, with at most one request at a time.
///
/// `open` first. After `open` or `start`, write the reports, then read reports into `receive`
/// until it gives something other than `nothing` and `keepalive`. An authenticator may send
/// keepalives, or reports for other channels, for ever: the caller must stop at some time of its
/// own, and then `cancel` and go on reading, or `open` again, which makes it forget the request.
pub const Channel = struct {
    /// Where responses are put together. A longer response is refused.
    buffer: []u8,
    report_size: u8 = max_report,
    id: u32 = broadcast,
    capabilities: Capabilities = .{},
    /// Major, minor and build number of the device, as the vendor counts.
    version: [3]u8 = @splat(0),
    waiting: ?Command = null,
    nonce: [8]u8 = undefined,
    /// Of the response being read; null before its first packet.
    length: ?usize = null,
    received: usize = 0,
    sequence: u8 = 0,

    pub const Error = error{
        /// Not what CTAPHID allows. Open the channel again.
        BadPacket,
        /// The response is longer than the buffer.
        ResponseTooLong,
    };

    pub const Received = union(enum) {
        /// Not the end of the response, or not for this channel.
        nothing,
        keepalive: KeepAlive,
        /// The channel is open; it was `open` that was answered.
        opened,
        /// The response, in `buffer`.
        message: []const u8,
        refused: Refusal,
    };

    /// Asks for a channel, or gives up what is under way on the one there is. `nonce` must be
    /// random: it tells the answer from those to other programs.
    pub fn open(c: *Channel, nonce: [8]u8) Packets {
        std.debug.assert(c.report_size >= 8 and c.report_size <= max_report);
        c.nonce = nonce;
        c.expect(.init);
        return c.packets(.init, &c.nonce);
    }

    /// `payload` must stay as it is until the packets are written.
    pub fn start(c: *Channel, command: Command, payload: []const u8) error{ NotOpen, RequestTooLong }!Packets {
        if (c.id == broadcast) return error.NotOpen;
        if (payload.len > maxMessage(c.report_size)) return error.RequestTooLong;
        c.expect(command);
        return c.packets(command, payload);
    }

    /// Asks the authenticator to give up a `cbor` request, which it then answers with the status
    /// `keepalive_cancel`. There is no answer to this itself.
    pub fn cancel(c: *const Channel) Packets {
        return c.packets(.cancel, "");
    }

    fn packets(c: *const Channel, command: Command, payload: []const u8) Packets {
        return .{ .channel = c.id, .command = command, .payload = payload, .size = c.report_size };
    }

    fn expect(c: *Channel, command: Command) void {
        c.waiting = command;
        c.length = null;
    }

    /// Takes a report as it was read, without a report number.
    pub fn receive(c: *Channel, report: []const u8) Error!Received {
        const command = c.waiting orelse return .nothing;
        if (report.len != c.report_size) return c.fail(error.BadPacket);
        if (std.mem.readInt(u32, report[0..4], .big) != c.id) return .nothing;
        var data: []const u8 = undefined;
        if (report[4] & 0x80 != 0) {
            const len = std.mem.readInt(u16, report[5..7], .big);
            data = report[7..];
            switch (@as(Command, @enumFromInt(report[4] & 0x7f))) {
                .keepalive => {
                    if (len != 1 or c.length != null) return c.fail(error.BadPacket);
                    return .{ .keepalive = @enumFromInt(data[0]) };
                },
                .@"error" => {
                    if (len != 1) return c.fail(error.BadPacket);
                    // Everybody without a channel hears the errors on the broadcast one.
                    c.waiting = null;
                    return .{ .refused = @enumFromInt(data[0]) };
                },
                else => |answered| {
                    // On the broadcast channel others are answered too.
                    if (answered != command) return if (c.id == broadcast) .nothing else c.fail(error.BadPacket);
                    if (c.length != null and c.id != broadcast) return c.fail(error.BadPacket);
                },
            }
            if (len > c.buffer.len) return c.fail(error.ResponseTooLong);
            c.length = len;
            c.received = 0;
            c.sequence = 0;
        } else {
            // What is left of a response given up earlier.
            if (c.length == null) return .nothing;
            if (report[4] != c.sequence) return c.fail(error.BadPacket);
            // 0x7f is the last there is; the one after it cannot be equal to 0x80.
            c.sequence += 1;
            data = report[5..];
        }
        const n = @min(c.length.? - c.received, data.len);
        @memcpy(c.buffer[c.received..][0..n], data[0..n]);
        c.received += n;
        if (c.received < c.length.?) return .nothing;
        const message = c.buffer[0..c.received];
        if (command != .init) {
            c.waiting = null;
            return .{ .message = message };
        }
        c.length = null;
        // Later versions may send more than 17 bytes.
        if (message.len < 17 or !std.mem.eql(u8, message[0..8], &c.nonce)) return .nothing;
        const id = std.mem.readInt(u32, message[8..12], .big);
        if (id == 0 or id == broadcast or (c.id != broadcast and id != c.id)) return c.fail(error.BadPacket);
        c.id = id;
        c.version = message[13..16].*;
        c.capabilities = @bitCast(message[16]);
        c.waiting = null;
        return .opened;
    }

    fn fail(c: *Channel, e: Error) Error {
        c.waiting = null;
        return e;
    }
};

pub const Interface = struct { input_size: u16, output_size: u16 };

/// Whether a HID report descriptor is that of a CTAPHID interface (section 11.2.8.2), and the
/// sizes of its reports. Null for anything else.
pub fn interface(report_descriptor: []const u8) ?Interface {
    var rest = report_descriptor;
    var page: u32 = 0;
    var usage: ?u32 = null;
    var size: u32 = 0;
    var count: u32 = 0;
    var found = false;
    var result: Interface = .{ .input_size = 0, .output_size = 0 };
    while (rest.len > 0) {
        const prefix = rest[0];
        const n: usize = if (prefix == 0xfe) return null else ([_]usize{ 0, 1, 2, 4 })[prefix & 3];
        if (rest.len < 1 + n) return null;
        const value: u32 = @intCast(std.mem.readVarInt(u32, rest[1..][0..n], .little));
        rest = rest[1 + n ..];
        switch (prefix & 0xfc) {
            0x04 => page = value,
            0x74 => size = value,
            0x94 => count = value,
            0x08 => usage = value,
            // A collection: the first must be the application collection.
            0xa0 => if (!found) {
                if (page != 0xf1d0 or usage != 0x01 or value != 1) return null;
                found = true;
            },
            // Input and Output.
            0x80, 0x90 => {
                const bytes = std.math.cast(u16, @as(u64, size) * count / 8) orelse return null;
                if (prefix & 0xfc == 0x80) result.input_size = bytes else result.output_size = bytes;
            },
            else => {},
        }
    }
    if (!found or result.input_size < 8 or result.output_size < 8) return null;
    return result;
}
