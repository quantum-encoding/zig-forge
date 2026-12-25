//! HID report descriptors (HID 1.11 §5, §6.2.2): the little bytecode program a device sends to
//! say how its reports are laid out. Parsed into a flat list of fields.
//!
//! The program is hostile input: item sizes are checked against the bytes left, the collection
//! and push stacks are fixed, and the fields, usages, report sizes and report ids are counted.

const std = @import("std");

pub const max_fields = 512;
/// Distinct usage ranges over the whole descriptor.
pub const max_usages = 2048;
pub const max_collection_depth = 32;
pub const max_push_depth = 8;
/// Bits in one report of one kind; 8 KiB of data.
pub const max_report_bits = 65536;
const max_reports = 256;
/// Usages named between two main items.
const max_local_usages = 512;

pub const Error = error{
    Truncated,
    /// End Collection or Pop with nothing open, or collections left open at the end.
    Unbalanced,
    /// A limit above was passed.
    TooComplex,
    /// Report ID 0, a report size over 256 bits, usages out of order.
    BadValue,
    OutOfMemory,
};

pub const Kind = enum(u2) { input, output, feature };

/// A usage is page << 16 | id.
pub const UsageRange = struct {
    first: u32,
    last: u32,
    /// Usages in the ranges of the same field before this one.
    before: u64,
};

pub const Field = struct {
    kind: Kind,
    /// 0 when the device does not number its reports.
    report_id: u8,
    /// From the first bit after the report id byte.
    bit_offset: u32,
    /// Bits per element.
    size: u16,
    count: u16,
    flags: Flags,
    logical_min: i32,
    logical_max: i32,
    /// Usage of the innermost application collection around it, 0 if none.
    application: u32,
    usage_start: u16,
    usage_len: u16,

    pub const Flags = packed struct(u16) {
        constant: bool,
        variable: bool,
        relative: bool,
        wrap: bool,
        non_linear: bool,
        no_preferred: bool,
        null_state: bool,
        volatile_: bool,
        buffered: bool,
        _: u7 = 0,
    };

    /// Element `i` of a report's bits. Null when it lies past the end of what arrived, or is
    /// wider than 32 bits.
    pub fn value(self: Field, bits: []const u8, i: u16) ?i64 {
        if (self.size == 0 or self.size > 32 or i >= self.count) return null;
        const at = @as(usize, self.bit_offset) + @as(usize, i) * self.size;
        if (at + self.size > bits.len * 8) return null;
        var v: u64 = 0;
        // At most 32 bits starting anywhere in a byte: five bytes.
        const first = at / 8;
        const last = (at + self.size - 1) / 8;
        for (bits[first .. last + 1], 0..) |b, n| v |= @as(u64, b) << @intCast(8 * n);
        v >>= @intCast(at % 8);
        v &= (@as(u64, 1) << @intCast(self.size)) - 1;
        if (self.logical_min < 0 and v >> @intCast(self.size - 1) != 0)
            return @as(i64, @intCast(v)) - (@as(i64, 1) << @intCast(self.size));
        return @intCast(v);
    }
};

/// Writes element `i` of `field` into a report's bits. False when it does not fit.
pub fn setValue(field: Field, bits: []u8, i: u16, v: u32) bool {
    if (field.size == 0 or field.size > 32 or i >= field.count) return false;
    const at = @as(usize, field.bit_offset) + @as(usize, i) * field.size;
    if (at + field.size > bits.len * 8) return false;
    for (0..field.size) |n| {
        const mask = @as(u8, 1) << @intCast((at + n) % 8);
        if (v >> @intCast(n) & 1 != 0) bits[(at + n) / 8] |= mask else bits[(at + n) / 8] &= ~mask;
    }
    return true;
}

pub const Report = struct { kind: Kind, id: u8, bits: u32 };

pub const Descriptor = struct {
    fields: []Field,
    usages: []UsageRange,
    reports: []Report,
    /// Reports start with their id.
    numbered: bool,

    pub fn deinit(self: *Descriptor, gpa: std.mem.Allocator) void {
        gpa.free(self.fields);
        gpa.free(self.usages);
        gpa.free(self.reports);
        self.* = undefined;
    }

    /// The usage of element `i`: for a variable field its own, for an array the one its value
    /// `i` (less the logical minimum) selects.
    pub fn usage(self: *const Descriptor, f: Field, i: u32) ?u32 {
        const list = self.usages[f.usage_start..][0..f.usage_len];
        // Halving, not walking: a key array asks this for every value of every report, and a
        // field can have hundreds of ranges.
        var low: usize = 0;
        var high = list.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (list[mid].before <= i) low = mid + 1 else high = mid;
        }
        if (low > 0) {
            const r = list[low - 1];
            const n: u32 = @intCast(i - r.before);
            if (n <= r.last - r.first) return r.first + n;
        }
        // "If there are more controls than usages, the last usage applies to the rest" (§6.2.2.8).
        if (f.flags.variable and list.len > 0) return list[list.len - 1].last;
        return null;
    }

    /// Usages of elements 0, 1, 2 … in turn, without searching from the start each time: a
    /// report can have thousands of elements and a field hundreds of ranges.
    pub fn walk(self: *const Descriptor, f: Field) Walker {
        return .{ .list = self.usages[f.usage_start..][0..f.usage_len] };
    }

    pub const Walker = struct {
        list: []const UsageRange,
        range: usize = 0,
        at: u32 = 0,

        pub fn next(self: *Walker) ?u32 {
            if (self.list.len == 0) return null;
            if (self.range == self.list.len) return self.list[self.list.len - 1].last;
            const r = self.list[self.range];
            const u = r.first + self.at;
            if (u == r.last) {
                self.range += 1;
                self.at = 0;
            } else self.at += 1;
            return u;
        }
    };

    /// Bytes of the longest report of a kind, id byte included.
    pub fn longest(self: *const Descriptor, kind: Kind) u32 {
        var bits: u32 = 0;
        for (self.reports) |r| if (r.kind == kind) {
            bits = @max(bits, r.bits);
        };
        if (bits == 0) return 0;
        return (bits + 7) / 8 + @intFromBool(self.numbered);
    }

    pub fn reportBytes(self: *const Descriptor, kind: Kind, id: u8) u32 {
        for (self.reports) |r| if (r.kind == kind and r.id == id)
            return (r.bits + 7) / 8 + @intFromBool(self.numbered);
        return 0;
    }
};

const Global = struct {
    usage_page: u16 = 0,
    logical_min: i32 = 0,
    logical_max: i32 = 0,
    report_size: u32 = 0,
    report_count: u32 = 0,
    report_id: u8 = 0,
};

/// A usage as a local item gave it. A four-byte usage is complete. A shorter one takes a usage
/// page, and which one the specification leaves open (§6.2.2.8); see `Parser.settlePages`.
const LocalUsage = struct { first: u32, last: u32, extended: bool };

const Parser = struct {
    gpa: std.mem.Allocator,
    fields: std.ArrayList(Field) = .empty,
    usages: std.ArrayList(UsageRange) = .empty,
    reports: std.ArrayList(Report) = .empty,
    global: Global = .{},
    stack: [max_push_depth]Global = undefined,
    stack_len: usize = 0,
    /// Application usage in force before each open collection.
    collections: [max_collection_depth]u32 = undefined,
    depth: usize = 0,
    application: u32 = 0,
    local: [max_local_usages]LocalUsage = undefined,
    local_len: usize = 0,
    usage_min: ?struct { v: u32, extended: bool } = null,
    in_delimiter: bool = false,
    delimiter_taken: bool = false,
    numbered: bool = false,

    fn addUsage(self: *Parser, u: LocalUsage) Error!void {
        // Of a delimited set of alternatives the first is the preferred one.
        if (self.in_delimiter) {
            if (self.delimiter_taken) return;
            self.delimiter_taken = true;
        }
        if (self.local_len == max_local_usages) return error.TooComplex;
        self.local[self.local_len] = if (u.extended) u else self.paged(u);
        self.local_len += 1;
    }

    fn paged(self: *const Parser, u: LocalUsage) LocalUsage {
        const page = @as(u32, self.global.usage_page) << 16;
        return .{ .first = page | (u.first & 0xffff), .last = page | (u.last & 0xffff), .extended = false };
    }

    /// Devices write the usage page both before their usages and after them. As Linux and
    /// hid-tools have it: a short usage takes the page in force where it stands, and at the
    /// main item the usages since the page last changed are given the page in force there.
    fn settlePages(self: *Parser) void {
        var i = self.local_len;
        while (i > 0) {
            i -= 1;
            const u = &self.local[i];
            if (u.extended) continue;
            if (u.first >> 16 == self.global.usage_page) return;
            u.* = self.paged(u.*);
        }
    }

    fn clearLocal(self: *Parser) void {
        self.local_len = 0;
        self.usage_min = null;
        self.in_delimiter = false;
        self.delimiter_taken = false;
    }

    fn main(self: *Parser, kind: Kind, data: u32) Error!void {
        const g = self.global;
        const report = for (self.reports.items) |*r| {
            if (r.kind == kind and r.id == g.report_id) break r;
        } else blk: {
            if (self.reports.items.len == max_reports) return error.TooComplex;
            try self.reports.append(self.gpa, .{ .kind = kind, .id = g.report_id, .bits = 0 });
            break :blk &self.reports.items[self.reports.items.len - 1];
        };
        const bits = std.math.mul(u32, g.report_size, g.report_count) catch return error.TooComplex;
        const offset = report.bits;
        if (bits > max_report_bits - offset) return error.TooComplex;
        report.bits += bits;
        const flags: Field.Flags = @bitCast(@as(u16, @truncate(data)));
        // Padding moves the offset and means nothing else.
        if (bits == 0 or flags.constant or self.local_len == 0) return;
        if (self.fields.items.len == max_fields) return error.TooComplex;
        const start = self.usages.items.len;
        if (start + self.local_len > max_usages) return error.TooComplex;
        var before: u64 = 0;
        for (self.local[0..self.local_len]) |u| {
            try self.usages.append(self.gpa, .{ .first = u.first, .last = u.last, .before = before });
            before += @as(u64, u.last - u.first) + 1;
        }
        try self.fields.append(self.gpa, .{
            .kind = kind,
            .report_id = g.report_id,
            .bit_offset = offset,
            .size = @intCast(g.report_size),
            .count = @intCast(@min(g.report_count, std.math.maxInt(u16))),
            .flags = flags,
            .logical_min = g.logical_min,
            .logical_max = g.logical_max,
            .application = self.application,
            .usage_start = @intCast(start),
            .usage_len = @intCast(self.local_len),
        });
    }

    fn run(self: *Parser, bytes: []const u8) Error!void {
        var pos: usize = 0;
        while (pos < bytes.len) {
            const prefix = bytes[pos];
            pos += 1;
            if (prefix == 0xfe) { // long item: data size, tag, data; none is defined
                if (bytes.len - pos < 2) return error.Truncated;
                const n: usize = bytes[pos];
                if (bytes.len - pos - 2 < n) return error.Truncated;
                pos += 2 + n;
                continue;
            }
            const size: usize = ([4]u8{ 0, 1, 2, 4 })[prefix & 3];
            if (bytes.len - pos < size) return error.Truncated;
            var u: u32 = 0;
            for (bytes[pos..][0..size], 0..) |b, n| u |= @as(u32, b) << @intCast(8 * n);
            pos += size;
            const s: i32 = switch (size) {
                1 => @as(i8, @bitCast(@as(u8, @truncate(u)))),
                2 => @as(i16, @bitCast(@as(u16, @truncate(u)))),
                else => @bitCast(u),
            };
            const tag = prefix >> 4;
            switch (@as(u2, @truncate(prefix >> 2))) {
                0 => { // main
                    self.settlePages();
                    switch (tag) {
                        0x8 => try self.main(.input, u),
                        0x9 => try self.main(.output, u),
                        0xb => try self.main(.feature, u),
                        0xa => {
                            if (self.depth == max_collection_depth) return error.TooComplex;
                            self.collections[self.depth] = self.application;
                            self.depth += 1;
                            if (u == 1) self.application = if (self.local_len > 0) self.local[0].first else 0;
                        },
                        0xc => {
                            if (self.depth == 0) return error.Unbalanced;
                            self.depth -= 1;
                            self.application = self.collections[self.depth];
                        },
                        else => {},
                    }
                    self.clearLocal();
                },
                1 => switch (tag) { // global
                    0x0 => self.global.usage_page = @truncate(u),
                    0x1 => self.global.logical_min = s,
                    // Devices write 25 FF for 0..255. With a minimum that is not negative the
                    // maximum cannot be either, so it is read unsigned.
                    0x2 => self.global.logical_max = if (self.global.logical_min < 0) s else @bitCast(u),
                    0x7 => {
                        if (u > 256) return error.BadValue;
                        self.global.report_size = u;
                    },
                    0x8 => {
                        if (u == 0 or u > 255) return error.BadValue;
                        self.global.report_id = @intCast(u);
                        self.numbered = true;
                    },
                    0x9 => {
                        if (u > max_report_bits) return error.TooComplex;
                        self.global.report_count = u;
                    },
                    0xa => {
                        if (self.stack_len == max_push_depth) return error.TooComplex;
                        self.stack[self.stack_len] = self.global;
                        self.stack_len += 1;
                    },
                    0xb => {
                        if (self.stack_len == 0) return error.Unbalanced;
                        self.stack_len -= 1;
                        self.global = self.stack[self.stack_len];
                    },
                    else => {}, // physical range, unit: not needed to read a value
                },
                2 => switch (tag) { // local
                    0x0 => try self.addUsage(.{ .first = u, .last = u, .extended = size == 4 }),
                    0x1 => self.usage_min = .{ .v = u, .extended = size == 4 },
                    0x2 => if (self.usage_min) |low| {
                        // When only one end is extended, both are in its page.
                        const last = if (low.extended and size != 4) (low.v & 0xffff0000) | u else u;
                        const first = if (size == 4 and !low.extended) (u & 0xffff0000) | low.v else low.v;
                        if (last < first) return error.BadValue;
                        try self.addUsage(.{ .first = first, .last = last, .extended = low.extended or size == 4 });
                        self.usage_min = null;
                    },
                    0xa => {
                        self.in_delimiter = u == 1;
                        self.delimiter_taken = false;
                    },
                    else => {},
                },
                3 => {}, // reserved
            }
        }
        if (self.depth != 0) return error.Unbalanced;
    }
};

pub fn parse(gpa: std.mem.Allocator, bytes: []const u8) Error!Descriptor {
    var p: Parser = .{ .gpa = gpa };
    errdefer {
        p.fields.deinit(gpa);
        p.usages.deinit(gpa);
        p.reports.deinit(gpa);
    }
    try p.run(bytes);
    const fields = try p.fields.toOwnedSlice(gpa);
    errdefer gpa.free(fields);
    const usages = try p.usages.toOwnedSlice(gpa);
    errdefer gpa.free(usages);
    return .{
        .fields = fields,
        .usages = usages,
        .reports = try p.reports.toOwnedSlice(gpa),
        .numbered = p.numbered,
    };
}

/// HID 1.11 Appendix B.1 and B.2: what a boot keyboard and a boot mouse send after
/// SET_PROTOCOL(boot), whatever their own descriptor says.
pub const boot_keyboard = [_]u8{
    0x05, 0x01, 0x09, 0x06, 0xa1, 0x01, 0x05, 0x07, 0x19, 0xe0, 0x29, 0xe7, 0x15, 0x00, 0x25, 0x01,
    0x75, 0x01, 0x95, 0x08, 0x81, 0x02, 0x95, 0x01, 0x75, 0x08, 0x81, 0x01, 0x95, 0x05, 0x75, 0x01,
    0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x91, 0x02, 0x95, 0x01, 0x75, 0x03, 0x91, 0x01, 0x95, 0x06,
    0x75, 0x08, 0x15, 0x00, 0x25, 0xff, 0x05, 0x07, 0x19, 0x00, 0x29, 0xff, 0x81, 0x00, 0xc0,
};
pub const boot_mouse = [_]u8{
    0x05, 0x01, 0x09, 0x02, 0xa1, 0x01, 0x09, 0x01, 0xa1, 0x00, 0x05, 0x09, 0x19, 0x01, 0x29, 0x03,
    0x15, 0x00, 0x25, 0x01, 0x95, 0x03, 0x75, 0x01, 0x81, 0x02, 0x95, 0x01, 0x75, 0x05, 0x81, 0x01,
    0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x15, 0x81, 0x25, 0x7f, 0x75, 0x08, 0x95, 0x02, 0x81, 0x06,
    0xc0, 0xc0,
};
