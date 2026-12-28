//! The SCSI commands a disk needs (SPC-4, SBC-3) and the Bulk-Only Transport frames that carry
//! them (USB Mass Storage Class, Bulk-Only Transport 1.0). Bytes in, bytes out; no state.

const std = @import("std");

pub const Direction = enum { none, in, out };

pub const Command = struct {
    cdb: [16]u8 = @splat(0),
    cdb_len: u8,
    direction: Direction,
    length: u32,
};

pub const Op = struct {
    pub const test_unit_ready: u8 = 0x00;
    pub const request_sense: u8 = 0x03;
    pub const inquiry: u8 = 0x12;
    pub const mode_sense6: u8 = 0x1a;
    pub const start_stop_unit: u8 = 0x1b;
    pub const read_capacity10: u8 = 0x25;
    pub const read10: u8 = 0x28;
    pub const write10: u8 = 0x2a;
    pub const synchronize_cache10: u8 = 0x35;
    pub const read16: u8 = 0x88;
    pub const write16: u8 = 0x8a;
    pub const service_action_in16: u8 = 0x9e;
};

pub fn testUnitReady() Command {
    return .{ .cdb_len = 6, .direction = .none, .length = 0 };
}

pub const sense_len = 18;
pub fn requestSense() Command {
    var c: Command = .{ .cdb_len = 6, .direction = .in, .length = sense_len };
    c.cdb[0] = Op.request_sense;
    c.cdb[4] = sense_len;
    return c;
}

pub const inquiry_len = 36;
pub fn inquiry() Command {
    var c: Command = .{ .cdb_len = 6, .direction = .in, .length = inquiry_len };
    c.cdb[0] = Op.inquiry;
    c.cdb[4] = inquiry_len;
    return c;
}

/// Asks the medium to spin up.
pub fn startUnit() Command {
    var c: Command = .{ .cdb_len = 6, .direction = .none, .length = 0 };
    c.cdb[0] = Op.start_stop_unit;
    c.cdb[4] = 1;
    return c;
}

pub fn readCapacity10() Command {
    var c: Command = .{ .cdb_len = 10, .direction = .in, .length = 8 };
    c.cdb[0] = Op.read_capacity10;
    return c;
}

pub fn readCapacity16() Command {
    var c: Command = .{ .cdb_len = 16, .direction = .in, .length = 32 };
    c.cdb[0] = Op.service_action_in16;
    c.cdb[1] = 0x10;
    std.mem.writeInt(u32, c.cdb[10..14], 32, .big);
    return c;
}

/// All mode pages; only the header is read, for the write-protect bit. 192 is the length other
/// hosts ask for, and so the one devices have been tested with.
pub fn modeSense() Command {
    var c: Command = .{ .cdb_len = 6, .direction = .in, .length = 192 };
    c.cdb[0] = Op.mode_sense6;
    c.cdb[2] = 0x3f;
    c.cdb[4] = 192;
    return c;
}

pub fn synchronizeCache() Command {
    var c: Command = .{ .cdb_len = 10, .direction = .none, .length = 0 };
    c.cdb[0] = Op.synchronize_cache10;
    return c;
}

/// READ or WRITE, the 10-byte form while the address fits it.
pub fn transfer(write: bool, lba: u64, blocks: u16, block_size: u32) Command {
    var c: Command = .{
        .cdb_len = 10,
        .direction = if (write) .out else .in,
        .length = @as(u32, blocks) * block_size,
    };
    if (lba + blocks <= 0x1_0000_0000) {
        c.cdb[0] = if (write) Op.write10 else Op.read10;
        std.mem.writeInt(u32, c.cdb[2..6], @intCast(lba), .big);
        std.mem.writeInt(u16, c.cdb[7..9], blocks, .big);
    } else {
        c.cdb_len = 16;
        c.cdb[0] = if (write) Op.write16 else Op.read16;
        std.mem.writeInt(u64, c.cdb[2..10], lba, .big);
        std.mem.writeInt(u32, c.cdb[10..14], blocks, .big);
    }
    return c;
}

pub const Inquiry = struct {
    /// 0 disk, 5 optical, 0x1f none.
    device_type: u5,
    removable: bool,
    /// Printable ASCII, trailing spaces removed.
    vendor: [8]u8,
    vendor_len: u8,
    product: [16]u8,
    product_len: u8,

    pub fn parse(b: []const u8) ?Inquiry {
        if (b.len < 5) return null;
        // Qualifier 0 is a unit that is there; anything else has nothing behind it.
        if (b[0] >> 5 != 0) return null;
        var i: Inquiry = .{
            .device_type = @truncate(b[0]),
            .removable = b[1] & 0x80 != 0,
            .vendor = undefined,
            .vendor_len = 0,
            .product = undefined,
            .product_len = 0,
        };
        if (b.len >= inquiry_len) {
            i.vendor_len = text(b[8..16], &i.vendor);
            i.product_len = text(b[16..32], &i.product);
        }
        return i;
    }

    fn text(from: []const u8, to: []u8) u8 {
        for (from, to) |c, *o| o.* = if (c >= 0x20 and c < 0x7f) c else ' ';
        return @intCast(std.mem.trimEnd(u8, to, " ").len);
    }
};

pub const Capacity = struct { blocks: u64, block_size: u32 };

pub const CapacityError = error{
    Short,
    /// Over 2 TiB of 512-byte blocks: READ CAPACITY(16) must be asked.
    NeedLong,
    /// A block size that is not a power of two from 512 to 4096, or a last block that makes
    /// the byte count overflow 64 bits.
    Unsupported,
};

pub fn parseCapacity10(b: []const u8) CapacityError!Capacity {
    if (b.len < 8) return error.Short;
    const last = std.mem.readInt(u32, b[0..4], .big);
    if (last == 0xffffffff) return error.NeedLong;
    return check(last, std.mem.readInt(u32, b[4..8], .big));
}

pub fn parseCapacity16(b: []const u8) CapacityError!Capacity {
    if (b.len < 12) return error.Short;
    return check(std.mem.readInt(u64, b[0..8], .big), std.mem.readInt(u32, b[8..12], .big));
}

fn check(last: u64, size: u32) CapacityError!Capacity {
    switch (size) {
        512, 1024, 2048, 4096 => {},
        else => return error.Unsupported,
    }
    if (last >= @as(u64, std.math.maxInt(u64)) / size) return error.Unsupported;
    return .{ .blocks = last + 1, .block_size = size };
}

/// The write-protect bit of a MODE SENSE(6) header; null when the header did not arrive.
pub fn writeProtected(b: []const u8) ?bool {
    if (b.len < 4) return null;
    return b[2] & 0x80 != 0;
}

pub const Sense = struct {
    key: u4,
    asc: u8,
    ascq: u8,
    /// It is about a command that had passed, and the one it answers was not carried out.
    deferred: bool = false,

    pub const none: Sense = .{ .key = 0, .asc = 0, .ascq = 0 };

    /// Fixed (70h, 71h) and descriptor (72h, 73h) formats.
    pub fn parse(b: []const u8) ?Sense {
        if (b.len < 1) return null;
        const deferred = b[0] & 1 != 0;
        return switch (b[0] & 0x7f) {
            0x70, 0x71 => if (b.len < 3) null else .{
                .key = @truncate(b[2]),
                .asc = if (b.len > 12 and b[7] >= 5) b[12] else 0,
                .ascq = if (b.len > 13 and b[7] >= 6) b[13] else 0,
                .deferred = deferred,
            },
            0x72, 0x73 => if (b.len < 4) null else .{ .key = @truncate(b[1]), .asc = b[2], .ascq = b[3], .deferred = deferred },
            else => null,
        };
    }

    /// Whether writes that had passed, and were not flushed, may be gone: the unit was reset or
    /// lost its power (29h), or one of them failed after all.
    pub fn losesWrites(self: Sense) bool {
        if (self.deferred) return self.key > 1;
        return self.key == 0x6 and self.asc == 0x29;
    }

    /// Whether a flush that ends so had begun, and is not to be tried again: the next one passes
    /// over what this one dropped. A unit that is not ready, or has news, has not begun.
    /// `refused`: the disk said that it failed, and not only the bus.
    pub fn endsFlush(self: Sense, refused: bool) bool {
        return !self.deferred and (self.key == 0xb or self.key == 0 and refused);
    }

    pub const Meaning = enum {
        /// Nothing wrong, or recovered.
        good,
        /// Try the same command again.
        retry,
        /// Spinning up or formatting: wait, then try again.
        becoming_ready,
        /// Needs START UNIT.
        stopped,
        no_medium,
        medium_changed,
        medium_error,
        write_protected,
        out_of_range,
        unsupported,
        failed,
    };

    /// SPC-4 tables 48 (sense keys) and 49 (additional codes).
    pub fn meaning(self: Sense) Meaning {
        if (self.deferred) return .retry;
        return switch (self.key) {
            0x1 => .good,
            0x0 => .retry,
            0x2 => switch (self.asc) {
                0x3a => .no_medium,
                0x04 => switch (self.ascq) {
                    0x02 => .stopped,
                    0x03 => .failed, // manual intervention required
                    else => .becoming_ready,
                },
                else => .becoming_ready,
            },
            0x3 => .medium_error,
            0x5 => switch (self.asc) {
                0x21 => .out_of_range,
                0x27 => .write_protected,
                else => .unsupported,
            },
            0x6 => switch (self.asc) {
                0x28, 0x3a => .medium_changed,
                0x2a => if (self.ascq == 0x09) .medium_changed else .retry, // capacity changed
                else => .retry,
            },
            0x7 => .write_protected,
            0xb => .retry, // aborted
            else => .failed,
        };
    }
};

pub const cbw_len = 31;
pub const csw_len = 13;

/// Command Block Wrapper (Bulk-Only Transport §5.1).
pub fn encodeCbw(tag: u32, lun: u4, c: *const Command) [cbw_len]u8 {
    var b: [cbw_len]u8 = @splat(0);
    std.mem.writeInt(u32, b[0..4], 0x43425355, .little); // "USBC"
    std.mem.writeInt(u32, b[4..8], tag, .little);
    std.mem.writeInt(u32, b[8..12], c.length, .little);
    b[12] = if (c.direction == .in) 0x80 else 0;
    b[13] = lun;
    b[14] = c.cdb_len;
    @memcpy(b[15..31], &c.cdb);
    return b;
}

pub const CommandStatus = enum { passed, failed };

pub const CswError = error{
    /// Not 13 bytes, wrong signature or tag, reserved status, or a residue larger than the
    /// transfer (§6.3): the two sides no longer agree where they are, so reset recovery.
    Invalid,
    /// bCSWStatus 02h, which asks for the same recovery (§6.6).
    PhaseError,
};

/// Command Status Wrapper (§5.2), checked against the command it must answer (§6.3).
pub fn decodeCsw(b: []const u8, tag: u32, length: u32) CswError!struct { status: CommandStatus, residue: u32 } {
    if (b.len != csw_len) return error.Invalid;
    if (std.mem.readInt(u32, b[0..4], .little) != 0x53425355) return error.Invalid; // "USBS"
    if (std.mem.readInt(u32, b[4..8], .little) != tag) return error.Invalid;
    const residue = std.mem.readInt(u32, b[8..12], .little);
    const status: CommandStatus = switch (b[12]) {
        0 => .passed,
        1 => .failed,
        2 => return error.PhaseError,
        else => return error.Invalid,
    };
    if (residue > length) return error.Invalid;
    return .{ .status = status, .residue = residue };
}
