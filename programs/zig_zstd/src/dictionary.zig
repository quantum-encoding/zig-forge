//! Dictionaries, RFC 8878 section 5: tables, offsets and content that a frame may
//! begin with, or only content.

const std = @import("std");
const bits = @import("bits.zig");
const block = @import("block.zig");
const fse = @import("fse.zig");
const huffman = @import("huffman.zig");
const tables = @import("tables.zig");

pub const Dictionary = struct {
    /// 0 is no number.
    id: u32 = 0,
    /// Belongs to the caller, and has to stay.
    content: []const u8,
    /// Null for one of content only.
    parts: ?*Parts = null,

    pub const Norm = struct {
        norm: [tables.match_codes]i16 = undefined,
        count: usize = 0,
        log: u4 = 0,

        pub fn slice(n: *const Norm) []const i16 {
            return n.norm[0..n.count];
        }
    };

    pub const Parts = struct {
        huffman: huffman.Table = .{},
        literal: fse.SequenceTable = .{},
        offset: fse.SequenceTable = .{},
        match: fse.SequenceTable = .{},
        repeat: [3]u32 = tables.repeat_default,
        // The same as they were described, which an encoder needs.
        weights: huffman.Weights = .{},
        literal_norm: Norm = .{},
        offset_norm: Norm = .{},
        match_norm: Norm = .{},
    };

    pub const Error = error{ Corrupt, OutOfMemory };

    /// `b` stays the caller's and has to live as long as the dictionary. Whatever does
    /// not begin like a dictionary is taken as content.
    pub fn init(gpa: std.mem.Allocator, b: []const u8) Error!Dictionary {
        if (b.len < 8 or bits.read32(b, 0) != tables.dictionary_magic) return raw(b);
        const p = try gpa.create(Parts);
        errdefer gpa.destroy(p);
        p.* = .{};
        const id = bits.read32(b, 4);
        if (id == 0) return error.Corrupt;
        var at: usize = 8;
        at += try p.weights.read(b[at..]);
        p.huffman.build(&p.weights);
        inline for (.{ .offset, .match, .literal }) |kind| {
            const n: *Norm = &@field(p, @tagName(kind) ++ "_norm");
            const k: fse.Kind = kind;
            const x = try fse.describe(b[at..], n.norm[0..k.symbols()], k.maxLog());
            n.count = x.count;
            n.log = x.log;
            @field(p, @tagName(kind)).build(k, n.slice(), x.log);
            at += x.bytes;
        }
        if (b.len - at < 12) return error.Corrupt;
        const content = b[at + 12 ..];
        for (&p.repeat, 0..) |*o, i| {
            o.* = bits.read32(b, at + 4 * i);
            if (o.* == 0 or o.* > content.len) return error.Corrupt;
        }
        return .{ .id = id, .content = content, .parts = p };
    }

    /// Content only, whatever it begins with.
    pub fn raw(b: []const u8) Dictionary {
        return .{ .content = b };
    }

    pub fn deinit(d: *Dictionary, gpa: std.mem.Allocator) void {
        if (d.parts) |p| gpa.destroy(p);
        d.* = undefined;
    }

    pub fn entropy(d: *const Dictionary) block.Entropy {
        const p = d.parts orelse return .{};
        return .{ .huffman = &p.huffman, .literal = &p.literal, .offset = &p.offset, .match = &p.match, .repeat = p.repeat };
    }
};
