//! Making a torrent out of files, whose contents pass through once and in order.

const std = @import("std");
const bencode = @import("bencode.zig");
const merkle = @import("merkle.zig");
const limits = @import("limits.zig");
const path = @import("path.zig");
const metainfo = @import("metainfo.zig");
const Allocator = std.mem.Allocator;
const Sha1 = std.crypto.hash.Sha1;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Format = enum { v1, v2, hybrid };

pub const Input = struct {
    /// With slashes, below the directory the torrent is named after. Ignored for a single file.
    path: []const u8,
    length: u64,
    executable: bool = false,
};

pub const Options = struct {
    name: []const u8,
    format: Format = .v2,
    /// The one input is the torrent, called `name`, instead of a file in a directory.
    single: bool = false,
    /// Zero for one that suits the size.
    piece_length: u32 = 0,
    private: bool = false,
    /// Announce URLs, a tier each.
    trackers: []const []const u8 = &.{},
    comment: []const u8 = "",
    /// Seconds since 1970; null leaves it out, and one input makes one torrent file.
    creation_date: ?i64 = null,
};

pub const Error = path.Error || error{
    InvalidPieceLength,
    InvalidFiles,
    InvalidTrackers,
    PathConflict,
    TooManyFiles,
    TooManyPieces,
    TooLarge,
    Empty,
};

/// More data than the file's length, or less.
pub const LengthError = error{LengthChanged};

pub fn suitablePieceLength(total: u64) u32 {
    var n: u32 = 64 << 10;
    while (n < 16 << 20 and total / n > 4096) n *= 2;
    return n;
}

/// `init`; then for each of `inputs`, which are now in the order of the torrent, `write` its
/// contents and `endFile`; then `finish`.
pub const Creator = struct {
    gpa: Allocator,
    options: Options,
    piece_length: u32,
    inputs: []Input,
    files: []Hashes,
    layer_bytes: []u8,
    /// Version 1's hashes, as far as `pieces_filled`.
    pieces: []u8 = &.{},
    pieces_filled: usize = 0,

    file: usize = 0,
    written: u64 = 0,
    block: Sha256 = .init(.{}),
    piece: merkle.Accumulator = .{},
    tree: merkle.Accumulator = .{},
    v1: Sha1 = .init(.{}),
    v1_at: u32 = 0,

    const Hashes = struct { root: merkle.Hash = merkle.zero, layer: []u8 = &.{}, filled: usize = 0 };

    /// `inputs` is sorted in place and, like the options, has to stay until the end.
    pub fn init(gpa: Allocator, inputs: []Input, options: Options) Error!Creator {
        try path.checkComponent(options.name);
        if (inputs.len > limits.max_files) return error.TooManyFiles;
        if (options.single and inputs.len != 1) return error.InvalidFiles;
        for (options.trackers) |t| if ((try metainfo.trackerUrl(t)).len != t.len) return error.InvalidTrackers;
        if (options.trackers.len > limits.max_trackers) return error.InvalidTrackers;
        var total: u64 = 0;
        for (inputs) |i| {
            if (i.length > limits.max_total - total) return error.TooLarge;
            total += i.length;
            if (options.single) continue;
            try path.check(i.path);
            if (std.mem.count(u8, i.path, "/") + 2 > limits.max_path_depth) return error.PathTooLong;
            if (i.path.len + 1 + options.name.len > limits.max_path) return error.PathTooLong;
        }
        if (total == 0) return error.Empty;
        const pl = if (options.piece_length != 0) options.piece_length else suitablePieceLength(total);
        if (pl < merkle.block_length or pl > limits.max_piece_length or @popCount(pl) != 1) return error.InvalidPieceLength;

        if (!options.single) {
            std.mem.sortUnstable(Input, inputs, {}, struct {
                fn less(_: void, a: Input, b: Input) bool {
                    return path.lessThan({}, a.path, b.path);
                }
            }.less);
            for (inputs[0 .. inputs.len - 1], inputs[1..]) |a, b| {
                if (std.mem.startsWith(u8, b.path, a.path) and (b.path.len == a.path.len or b.path[a.path.len] == '/')) return error.PathConflict;
            }
        }

        var pieces: u64 = 0;
        for (inputs) |i| pieces += merkle.parts(i.length, pl);
        if (options.format == .v1) pieces = merkle.parts(total, pl);
        if (pieces > limits.max_pieces) return error.TooManyPieces;

        var c: Creator = .{ .gpa = gpa, .options = options, .piece_length = pl, .inputs = inputs, .files = &.{}, .layer_bytes = &.{} };
        errdefer c.deinit();
        if (options.format != .v2) c.pieces = try gpa.alloc(u8, @intCast(pieces * 20));
        if (options.format != .v1) {
            c.files = try gpa.alloc(Hashes, inputs.len);
            @memset(c.files, .{});
            c.piece = .{};
            c.tree = .{ .base = c.pieceLayer() };
            var layered: usize = 0;
            for (inputs) |i| layered += c.layerSize(i);
            c.layer_bytes = try gpa.alloc(u8, layered);
            var rest = c.layer_bytes;
            for (inputs, c.files) |i, *f| {
                f.layer = rest[0..c.layerSize(i)];
                rest = rest[f.layer.len..];
            }
        }
        return c;
    }

    pub fn deinit(c: *Creator) void {
        c.gpa.free(c.pieces);
        c.gpa.free(c.files);
        c.gpa.free(c.layer_bytes);
        c.* = undefined;
    }

    fn pieceLayer(c: *const Creator) usize {
        return merkle.layersAbove(c.piece_length / merkle.block_length);
    }
    fn layerSize(c: *const Creator, i: Input) usize {
        return if (i.length <= c.piece_length) 0 else @intCast(merkle.layerLength(i.length, c.pieceLayer()) * 32);
    }

    pub fn write(c: *Creator, bytes: []const u8) LengthError!void {
        const length = c.inputs[c.file].length;
        if (bytes.len > length - c.written) return error.LengthChanged;
        var rest = bytes;
        while (rest.len != 0) {
            const in_block: u32 = @intCast(c.written % merkle.block_length);
            const n: u32 = @intCast(@min(rest.len, merkle.block_length - in_block));
            const part = rest[0..n];
            rest = rest[n..];
            c.written += n;
            if (c.options.format != .v2) c.writeV1(part);
            if (c.options.format != .v1) {
                c.block.update(part);
                if (in_block + n == merkle.block_length) c.endBlock();
            }
        }
    }

    fn writeV1(c: *Creator, bytes: []const u8) void {
        var rest = bytes;
        while (rest.len != 0) {
            const n: u32 = @intCast(@min(rest.len, c.piece_length - c.v1_at));
            c.v1.update(rest[0..n]);
            rest = rest[n..];
            c.v1_at += n;
            if (c.v1_at == c.piece_length) c.endPieceV1();
        }
    }
    fn endPieceV1(c: *Creator) void {
        c.pieces[c.pieces_filled..][0..20].* = c.v1.finalResult();
        c.pieces_filled += 20;
        c.v1 = .init(.{});
        c.v1_at = 0;
    }

    fn endBlock(c: *Creator) void {
        c.piece.add(c.block.finalResult());
        c.block = .init(.{});
        if (c.piece.count == c.piece_length / merkle.block_length and c.files[c.file].layer.len != 0) c.endPiece();
    }
    fn endPiece(c: *Creator) void {
        const f = &c.files[c.file];
        const root = c.piece.root(c.pieceLayer());
        c.piece = .{};
        f.layer[f.filled..][0..32].* = root;
        f.filled += 32;
        c.tree.add(root);
    }

    pub fn endFile(c: *Creator) LengthError!void {
        const length = c.inputs[c.file].length;
        if (c.written != length) return error.LengthChanged;
        if (c.options.format != .v1 and length != 0) {
            const f = &c.files[c.file];
            if (length % merkle.block_length != 0) c.endBlock();
            if (f.layer.len == 0) {
                f.root = c.piece.root(merkle.layersAbove(c.piece.count));
            } else {
                if (c.piece.count != 0) c.endPiece();
                f.root = c.tree.root(merkle.layersAbove(c.tree.count));
            }
            c.piece = .{};
            c.tree = .{ .base = c.pieceLayer() };
        }
        if (c.options.format == .hybrid) {
            var pad = c.paddingAfter(c.file);
            const zeros: [4096]u8 = @splat(0);
            while (pad != 0) {
                const n = @min(pad, zeros.len);
                c.writeV1(zeros[0..n]);
                pad -= n;
            }
        }
        c.file += 1;
        c.written = 0;
        if (c.file == c.inputs.len and c.v1_at != 0) c.endPieceV1();
    }

    /// The reference creator pads the last file too, unless it is the only one.
    fn paddingAfter(c: *const Creator, file: usize) u32 {
        if (c.options.format != .hybrid or c.inputs.len == 1) return 0;
        const over: u32 = @intCast(c.inputs[file].length % c.piece_length);
        return if (over == 0) 0 else c.piece_length - over;
    }

    /// Write the torrent file.
    pub fn finish(c: *Creator, w: *std.Io.Writer) (std.Io.Writer.Error || Allocator.Error)!void {
        std.debug.assert(c.file == c.inputs.len);
        const e: bencode.Encoder = .{ .w = w };
        const o = &c.options;
        try e.beginDict();
        if (o.trackers.len != 0) try e.keyString("announce", o.trackers[0]);
        if (o.trackers.len > 1) {
            try e.string("announce-list");
            try e.beginList();
            for (o.trackers) |t| {
                try e.beginList();
                try e.string(t);
                try e.end();
            }
            try e.end();
        }
        if (o.comment.len != 0) try e.keyString("comment", o.comment);
        if (o.creation_date) |d| try e.keyInt("creation date", d);
        try e.string("info");
        try c.writeInfo(e);
        if (o.format != .v1) try c.writeLayers(e);
        try e.end();
    }

    fn writeInfo(c: *Creator, e: bencode.Encoder) std.Io.Writer.Error!void {
        const o = &c.options;
        const v1 = o.format != .v2;
        try e.beginDict();
        if (o.single and v1 and c.inputs[0].executable) try e.keyString("attr", "x");
        if (o.format != .v1) {
            try e.string("file tree");
            try c.writeTree(e);
        }
        if (v1 and !o.single) {
            try e.string("files");
            try e.beginList();
            for (c.inputs, 0..) |i, n| {
                try e.beginDict();
                if (i.executable) try e.keyString("attr", "x");
                try e.keyInt("length", @intCast(i.length));
                try e.string("path");
                try e.beginList();
                var parts = std.mem.splitScalar(u8, i.path, '/');
                while (parts.next()) |p| try e.string(p);
                try e.end();
                try e.end();
                const pad = c.paddingAfter(n);
                if (pad == 0) continue;
                try e.beginDict();
                try e.keyString("attr", "p");
                try e.keyInt("length", pad);
                try e.string("path");
                try e.beginList();
                try e.string(".pad");
                try e.stringHeader(std.fmt.count("{d}", .{pad}));
                try e.w.print("{d}", .{pad});
                try e.end();
                try e.end();
            }
            try e.end();
        }
        if (v1 and o.single) try e.keyInt("length", @intCast(c.inputs[0].length));
        if (o.format != .v1) try e.keyInt("meta version", 2);
        try e.keyString("name", o.name);
        try e.keyInt("piece length", c.piece_length);
        if (v1) try e.keyString("pieces", c.pieces);
        if (o.private) try e.keyInt("private", 1);
        try e.end();
    }

    fn writeTree(c: *Creator, e: bencode.Encoder) std.Io.Writer.Error!void {
        try e.beginDict();
        if (c.options.single) {
            try c.writeLeaf(e, 0, c.options.name);
            return e.end();
        }
        // The directory whose dictionary is open, with a slash at its end.
        var open: []const u8 = "";
        for (c.inputs, 0..) |i, n| {
            const slash = if (std.mem.lastIndexOfScalar(u8, i.path, '/')) |s| s + 1 else 0;
            const dir = i.path[0..slash];
            while (!std.mem.startsWith(u8, dir, open)) {
                try e.end();
                const up = std.mem.lastIndexOfScalar(u8, open[0 .. open.len - 1], '/');
                open = if (up) |s| open[0 .. s + 1] else "";
            }
            var parts = std.mem.tokenizeScalar(u8, dir[open.len..], '/');
            while (parts.next()) |p| {
                try e.string(p);
                try e.beginDict();
            }
            open = dir;
            try c.writeLeaf(e, n, i.path[slash..]);
        }
        for (0..std.mem.count(u8, open, "/")) |_| try e.end();
        try e.end();
    }

    fn writeLeaf(c: *Creator, e: bencode.Encoder, n: usize, name: []const u8) std.Io.Writer.Error!void {
        const i = c.inputs[n];
        try e.string(name);
        try e.beginDict();
        try e.string("");
        try e.beginDict();
        if (i.executable) try e.keyString("attr", "x");
        try e.keyInt("length", @intCast(i.length));
        if (i.length != 0) try e.keyString("pieces root", &c.files[n].root);
        try e.end();
        try e.end();
    }

    fn writeLayers(c: *Creator, e: bencode.Encoder) (std.Io.Writer.Error || Allocator.Error)!void {
        var order: std.ArrayList(*const Hashes) = .empty;
        defer order.deinit(c.gpa);
        for (c.files) |*f| if (f.layer.len != 0) try order.append(c.gpa, f);
        std.mem.sortUnstable(*const Hashes, order.items, {}, struct {
            fn less(_: void, a: *const Hashes, b: *const Hashes) bool {
                return std.mem.order(u8, &a.root, &b.root) == .lt;
            }
        }.less);
        try e.string("piece layers");
        try e.beginDict();
        for (order.items, 0..) |f, n| {
            // Files with the same contents share one entry.
            if (n != 0 and std.mem.eql(u8, &order.items[n - 1].root, &f.root)) continue;
            try e.keyString(&f.root, f.layer);
        }
        try e.end();
    }
};
