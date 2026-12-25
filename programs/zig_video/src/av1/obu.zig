//! OBU framing: the low-overhead format of AV1 spec section 5.2 and the length-delimited format of
//! Annex B. Slices into the caller's buffer; allocates nothing.

const bits = @import("bits.zig");

pub const Error = bits.Error;

pub const Type = enum(u4) {
    reserved0 = 0,
    sequence_header = 1,
    temporal_delimiter = 2,
    frame_header = 3,
    tile_group = 4,
    metadata = 5,
    frame = 6,
    redundant_frame_header = 7,
    tile_list = 8,
    padding = 15,
    _,
};

pub const Obu = struct {
    type: Type,
    has_extension: bool,
    temporal_id: u3,
    spatial_id: u2,
    payload: []const u8,

    /// Whether the OBU belongs to the operating point `idc` (section 5.3.1). Sequence headers and
    /// temporal delimiters always do.
    pub fn inOperatingPoint(self: Obu, idc: u12) bool {
        if (self.type == .sequence_header or self.type == .temporal_delimiter) return true;
        if (idc == 0 or !self.has_extension) return true;
        const temporal = (idc >> self.temporal_id) & 1;
        const spatial = (idc >> (@as(u4, self.spatial_id) + 8)) & 1;
        return temporal == 1 and spatial == 1;
    }
};

const Header = struct { obu: Obu, has_size: bool, len: usize };

fn parseHeader(data: []const u8) Error!Header {
    if (data.len < 1) return error.EndOfData;
    const b = data[0];
    if (b & 0x80 != 0) return error.InvalidBitstream; // obu_forbidden_bit
    var h: Header = .{
        .obu = .{
            .type = @fromBackingInt(@intCast(@as(u4, @truncate(b >> 3)))),
            .has_extension = b & 4 != 0,
            .temporal_id = 0,
            .spatial_id = 0,
            .payload = &.{},
        },
        .has_size = b & 2 != 0,
        .len = 1,
    };
    if (h.obu.has_extension) {
        if (data.len < 2) return error.EndOfData;
        h.obu.temporal_id = @truncate(data[1] >> 5);
        h.obu.spatial_id = @truncate(data[1] >> 3);
        h.len = 2;
    }
    return h;
}

/// Iterates the OBUs of one temporal unit (or any run of whole OBUs) in the low-overhead format.
/// An OBU without a size field runs to the end of the data, as containers allow for the last one.
pub const Iterator = struct {
    data: []const u8,

    pub fn next(self: *Iterator) Error!?Obu {
        if (self.data.len == 0) return null;
        var h = try parseHeader(self.data);
        var size: usize = self.data.len - h.len;
        if (h.has_size) {
            const leb = try bits.readLeb128(self.data[h.len..]);
            h.len += leb.len;
            size = leb.value;
        }
        if (size > self.data.len - h.len) return error.EndOfData;
        h.obu.payload = self.data[h.len..][0..size];
        self.data = self.data[h.len + size ..];
        return h.obu;
    }
};

/// Iterates the OBUs of one Annex B temporal_unit( ) body (after temporal_unit_size).
pub const AnnexBIterator = struct {
    data: []const u8,
    frame_unit: []const u8 = &.{},

    pub fn next(self: *AnnexBIterator) Error!?Obu {
        while (self.frame_unit.len == 0) {
            if (self.data.len == 0) return null;
            self.frame_unit = try takeSized(&self.data);
        }
        const body = try takeSized(&self.frame_unit);
        var it: Iterator = .{ .data = body };
        const o = (try it.next()) orelse return error.InvalidBitstream;
        // obu_size, when present, must agree with obu_length.
        if (it.data.len != 0) return error.InvalidBitstream;
        return o;
    }
};

/// Takes a leb128 length and that many bytes from the front of `data`.
pub fn takeSized(data: *[]const u8) Error![]const u8 {
    const leb = try bits.readLeb128(data.*);
    const rest = data.*[leb.len..];
    if (leb.value > rest.len) return error.EndOfData;
    data.* = rest[leb.value..];
    return rest[0..leb.value];
}
