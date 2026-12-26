//! Torrent files: version 1 (BEP 3 with the padding files of BEP 47), version 2 (BEP 52) and
//! hybrids of both. What does not describe one consistent set of safely named files is refused.

const std = @import("std");
const bencode = @import("bencode.zig");
const merkle = @import("merkle.zig");
const limits = @import("limits.zig");
const path = @import("path.zig");
const Allocator = std.mem.Allocator;
const Dict = bencode.Dict;
const Sha1 = std.crypto.hash.Sha1;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Error = bencode.Error || path.Error || error{
    NotATorrent,
    /// A `meta version` this code does not know, or none beside version 2's keys.
    UnsupportedVersion,
    InvalidPieceLength,
    InvalidPieces,
    InvalidFiles,
    InvalidFileTree,
    InvalidPaddingFile,
    SymlinksUnsupported,
    /// Two files with one path, or a file where another needs a directory.
    PathConflict,
    TooManyFiles,
    TooManyPieces,
    TooLarge,
    /// No file has any contents.
    Empty,
    /// The two halves of a hybrid torrent describe different files.
    InconsistentHybrid,
    InvalidPieceLayers,
    InvalidTrackers,
};

pub const File = struct {
    /// With slashes, below the directory a download goes to. All begin with one name,
    /// `Metainfo.top`.
    /// Empty for padding.
    path: []const u8,
    length: u64,
    /// Where it begins in the space the pieces divide.
    offset: u64,
    padding: bool = false,
    executable: bool = false,
    /// Version 2: the root of the file's hash tree; null for an empty file.
    root: ?merkle.Hash = null,
    /// Version 2: one hash for each piece, checked against `root`. Empty when the file fits in
    /// one piece, whose hash is then `root`, or when the hashes are not known yet.
    layer: []const u8 = "",

    pub fn end(f: *const File) u64 {
        return f.offset + f.length;
    }
};

pub const Extent = struct {
    /// Index in `files`.
    file: u32,
    /// In the file.
    offset: u64,
    length: u32,
};

pub const Metainfo = struct {
    /// The info dictionary as it was found.
    info: []const u8,
    /// SHA-1 of `info`, if the torrent has a version 1 half.
    v1: ?[20]u8,
    /// SHA-256 of `info`, if it has a version 2 half.
    v2: ?merkle.Hash,
    name: []const u8,
    private: bool,
    piece_length: u32,
    piece_count: u32,
    /// In the order of the piece space, padding included.
    files: []File,
    /// Version 1: 20 bytes for each piece.
    pieces: []const u8,
    /// The end of the piece space.
    total: u64,
    /// Bytes of the files, without padding.
    data_total: u64,
    /// Tiers of announce URLs (BEP 12).
    trackers: []const []const []const u8 = &.{},
    layers_complete: bool = false,

    /// The one file or directory everything is in: the torrent's name, but for a single file of
    /// version 2, which has its own.
    pub fn top(m: *const Metainfo) []const u8 {
        for (m.files) |*f| if (!f.padding) return f.path[0 .. std.mem.indexOfScalar(u8, f.path, '/') orelse f.path.len];
        unreachable; // a torrent without data is refused
    }

    /// The first file, padding included, with bytes at or after `offset`.
    pub fn fileAt(m: *const Metainfo, offset: u64) usize {
        var low: usize = 0;
        var high = m.files.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (m.files[mid].end() > offset) high = mid else low = mid + 1;
        }
        while (low < m.files.len and m.files[low].length == 0) low += 1;
        return low;
    }

    pub fn pieceStart(m: *const Metainfo, piece: u32) u64 {
        return @as(u64, piece) * m.piece_length;
    }

    /// The bytes of a piece that peers send: up to the end of the file in version 2, where the
    /// padding of a hybrid needs no sending.
    pub fn pieceLength(m: *const Metainfo, piece: u32) u32 {
        const start = m.pieceStart(piece);
        const limit = if (m.v2 != null) m.files[m.fileAt(start)].end() else m.total;
        return @intCast(@min(m.piece_length, limit - start));
    }

    /// The bytes the version 1 hash covers, padding included.
    pub fn pieceLengthV1(m: *const Metainfo, piece: u32) u32 {
        return @intCast(@min(m.piece_length, m.total - m.pieceStart(piece)));
    }

    /// Where the bytes from `begin` on in `piece` are, one file after another. What lies
    /// between the files of a version 2 torrent is in none of them.
    pub fn extents(m: *const Metainfo, piece: u32, begin: u32, length: u32) ExtentIterator {
        const start = m.pieceStart(piece) + begin;
        return .{ .files = m.files, .next_file = m.fileAt(start), .at = start, .end = start + length };
    }

    pub const ExtentIterator = struct {
        files: []const File,
        next_file: usize,
        at: u64,
        end: u64,

        pub fn next(it: *ExtentIterator) ?Extent {
            while (it.next_file < it.files.len) {
                const f = &it.files[it.next_file];
                if (f.offset >= it.end) return null;
                const from = @max(f.offset, it.at);
                const to = @min(f.end(), it.end);
                defer it.next_file += 1;
                if (from >= to) continue;
                return .{ .file = @intCast(it.next_file), .offset = from - f.offset, .length = @intCast(to - from) };
            }
            return null;
        }
    };

    /// The hash tree's node that covers `piece`; null when it is not known yet.
    pub fn pieceRoot(m: *const Metainfo, piece: u32) ?merkle.Hash {
        const start = m.pieceStart(piece);
        const f = &m.files[m.fileAt(start)];
        if (f.length <= m.piece_length) return f.root;
        const index: usize = @intCast((start - f.offset) / m.piece_length);
        return if (f.layer.len == 0) null else f.layer[index * 32 ..][0..32].*;
    }

    pub const Check = enum {
        good,
        bad,
        /// Version 2: the piece's own hash has to be fetched first.
        unknown,
    };

    /// Whether `data`, `pieceLength` bytes, is the piece. A hybrid's has to be right in both ways.
    pub fn check(m: *const Metainfo, piece: u32, data: []const u8) Check {
        std.debug.assert(data.len == m.pieceLength(piece));
        if (m.v2 != null) {
            const root = m.pieceRoot(piece) orelse return .unknown;
            const f = &m.files[m.fileAt(m.pieceStart(piece))];
            const layers = merkle.layersAbove(merkle.blockCount(@min(f.length, m.piece_length)));
            // Pieces of a longer file are all as high as a whole one.
            const height = if (f.length > m.piece_length) m.pieceLayer() else layers;
            if (!std.mem.eql(u8, &merkle.rootOfData(data, height), &root)) return .bad;
        }
        if (m.v1 != null) {
            var h = Sha1.init(.{});
            h.update(data);
            var rest = m.pieceLengthV1(piece) - data.len;
            const zeros: [4096]u8 = @splat(0);
            while (rest != 0) {
                const n = @min(rest, zeros.len);
                h.update(zeros[0..n]);
                rest -= n;
            }
            if (!std.mem.eql(u8, &h.finalResult(), m.pieces[@as(usize, piece) * 20 ..][0..20])) return .bad;
        }
        return .good;
    }

    /// Version 2: the tree layer whose hashes cover one piece each.
    pub fn pieceLayer(m: *const Metainfo) usize {
        return merkle.layersAbove(m.piece_length / merkle.block_length);
    }

    /// Whether every piece can be checked.
    pub fn layersComplete(m: *const Metainfo) bool {
        if (m.v2 == null) return true;
        for (m.files) |*f| if (f.length > m.piece_length and f.layer.len == 0) return false;
        return true;
    }

    /// The same, looked up again only while the answer is no.
    pub fn layersCompleteCached(m: *Metainfo) bool {
        if (!m.layers_complete) m.layers_complete = m.layersComplete();
        return m.layers_complete;
    }

    /// Accept `hashes` as the piece layer of every file with this root, if they are.
    /// They have to live as long as `m`.
    pub fn setLayer(m: *Metainfo, root: *const merkle.Hash, hashes: []const u8) error{InvalidPieceLayers}!void {
        var found = false;
        for (m.files) |*f| if (f.root) |*x| if (std.mem.eql(u8, x, root)) try m.setOne(f, hashes, &found);
        if (!found) return error.InvalidPieceLayers;
    }

    /// The same for files, by their index, that are known to have one root.
    pub fn setLayerOf(m: *Metainfo, files: []const u32, hashes: []const u8) error{InvalidPieceLayers}!void {
        var found = false;
        for (files) |i| try m.setOne(&m.files[i], hashes, &found);
        if (!found) return error.InvalidPieceLayers;
    }

    fn setOne(m: *const Metainfo, f: *File, hashes: []const u8, checked: *bool) error{InvalidPieceLayers}!void {
        if (f.length <= m.piece_length) return;
        if (!checked.* and !layerFits(f, m.pieceLayer(), hashes)) return error.InvalidPieceLayers;
        checked.* = true;
        f.layer = hashes;
    }
};

fn layerFits(f: *const File, layer: usize, hashes: []const u8) bool {
    if (hashes.len % 32 != 0 or hashes.len / 32 != merkle.layerLength(f.length, layer)) return false;
    return std.mem.eql(u8, &merkle.rootOfLayer(hashes, layer), &f.root.?);
}

/// A whole torrent file. The result points into `bytes` and `arena`; the caller frees the arena
/// as a whole, after an error too.
pub fn parse(arena: Allocator, bytes: []const u8) Error!Metainfo {
    if (bytes.len > limits.max_metainfo) return error.TooLarge;
    const top = try bencode.parse(arena, bytes, .{});
    if (top != .dict) return error.NotATorrent;
    const info = top.dict.getDict("info") orelse return error.NotATorrent;
    var m = try fromInfo(arena, info);
    if (top.dict.get("piece layers")) |v| {
        if (v != .dict) return error.InvalidPieceLayers;
        if (m.v2 != null) try setLayers(arena, &m, v.dict);
    }
    m.trackers = try parseTrackers(arena, top.dict);
    return m;
}

/// An info dictionary alone, as peers send it (BEP 9). Whether it is the one wanted is for the
/// caller to check, by its hash.
pub fn parseInfo(arena: Allocator, info: []const u8) Error!Metainfo {
    if (info.len > limits.max_metainfo) return error.TooLarge;
    const v = try bencode.parse(arena, info, .{});
    if (v != .dict) return error.NotATorrent;
    return fromInfo(arena, v.dict);
}

fn fromInfo(arena: Allocator, info: Dict) Error!Metainfo {
    const has_v2 = if (info.get("meta version")) |v| blk: {
        if (v != .int or v.int != 2) return error.UnsupportedVersion;
        break :blk true;
    } else false;
    if (!has_v2 and info.get("file tree") != null) return error.UnsupportedVersion;
    const has_v1 = info.get("pieces") != null;
    if (!has_v1 and !has_v2) return error.NotATorrent;
    // Half of a version 1 half.
    if (!has_v1 and (info.get("files") != null or info.get("length") != null)) return error.InvalidPieces;

    const piece_length = info.getInt("piece length") orelse return error.InvalidPieceLength;
    if (piece_length < 1 or piece_length > limits.max_piece_length) return error.InvalidPieceLength;
    if (has_v2 and (piece_length < merkle.block_length or @popCount(piece_length) != 1)) return error.InvalidPieceLength;

    const name = info.getString("name") orelse return error.UnsafePath;
    try path.checkComponent(name);

    var r: Reader = .{ .arena = arena, .name = name, .piece_length = @intCast(piece_length) };
    var files: []File = undefined;
    if (has_v1) files = try r.filesV1(info);
    if (has_v2) {
        const tree = info.getDict("file tree") orelse return error.InvalidFileTree;
        const single = if (has_v1) info.get("length") != null else isSingle(tree);
        const from_tree = try r.filesV2(tree, single);
        if (has_v1) try merge(files, from_tree, r.piece_length) else files = from_tree;
    }

    var total: u64 = 0;
    var data_total: u64 = 0;
    for (files) |*f| {
        total = @max(total, f.end());
        if (!f.padding) data_total += f.length;
    }
    if (data_total == 0) return error.Empty;
    const count = merkle.parts(total, @intCast(piece_length));
    if (count > limits.max_pieces) return error.TooManyPieces;
    var pieces: []const u8 = "";
    if (has_v1) {
        pieces = info.getString("pieces") orelse return error.InvalidPieces;
        if (pieces.len != count * 20) return error.InvalidPieces;
    }
    try checkConflicts(arena, files);
    if (has_v2) try checkRoots(arena, files);

    var m: Metainfo = .{
        .info = info.raw,
        .v1 = null,
        .v2 = null,
        .name = name,
        .private = if (info.getInt("private")) |n| n == 1 else false,
        .piece_length = @intCast(piece_length),
        .piece_count = @intCast(count),
        .files = files,
        .pieces = pieces,
        .total = total,
        .data_total = data_total,
    };
    if (has_v1) {
        m.v1 = @as([20]u8, undefined);
        Sha1.hash(info.raw, &m.v1.?, .{});
    }
    if (has_v2) {
        m.v2 = @as(merkle.Hash, undefined);
        Sha256.hash(info.raw, &m.v2.?, .{});
    }
    return m;
}

/// Nothing but one file at the top is a torrent of a single file, whatever its name (BEP 52,
/// "Interpreting paths").
fn isSingle(tree: Dict) bool {
    if (tree.entries.len != 1) return false;
    const node = tree.entries[0].value;
    return node == .dict and node.dict.get("") != null;
}

const Reader = struct {
    arena: Allocator,
    name: []const u8,
    piece_length: u32,
    /// The end of the last file.
    at: u64 = 0,
    files: std.ArrayList(File) = .empty,

    const Attributes = struct { padding: bool = false, executable: bool = false };

    fn attributes(d: Dict) Error!Attributes {
        const v = d.get("attr") orelse return .{};
        if (v != .string) return error.InvalidFiles;
        var a: Attributes = .{};
        for (v.string) |c| switch (c) {
            'p' => a.padding = true,
            'x' => a.executable = true,
            'l' => return error.SymlinksUnsupported,
            else => {},
        };
        return a;
    }

    fn fileLength(d: Dict) Error!u64 {
        const n = d.getInt("length") orelse return error.InvalidFiles;
        if (n < 0) return error.InvalidFiles;
        if (n > limits.max_total) return error.TooLarge;
        return @intCast(n);
    }

    fn append(r: *Reader, file: File) Error!void {
        if (r.files.items.len == limits.max_files * 2) return error.TooManyFiles; // with padding
        if (file.end() > limits.max_total) return error.TooLarge;
        r.at = file.end();
        try r.files.append(r.arena, file);
    }

    fn filesV1(r: *Reader, info: Dict) Error![]File {
        if (info.get("length") != null) {
            if (info.get("files") != null) return error.InvalidFiles;
            const a = try attributes(info);
            if (a.padding) return error.InvalidPaddingFile;
            try r.append(.{ .path = r.name, .length = try fileLength(info), .offset = 0, .executable = a.executable });
            return r.files.items;
        }
        for (info.getList("files") orelse return error.InvalidFiles) |v| {
            if (v != .dict) return error.InvalidFiles;
            const a = try attributes(v.dict);
            const length = try fileLength(v.dict);
            var joined: []const u8 = "";
            if (!a.padding) {
                const parts = v.dict.getList("path") orelse return error.InvalidFiles;
                if (parts.len == 0) return error.UnsafePath;
                if (parts.len >= limits.max_path_depth) return error.PathTooLong;
                var names: [limits.max_path_depth][]const u8 = undefined;
                names[0] = r.name;
                for (parts, names[1..][0..parts.len]) |part, *slot| {
                    if (part != .string) return error.InvalidFiles;
                    slot.* = part.string;
                }
                joined = try path.join(r.arena, names[0 .. parts.len + 1]);
            }
            try r.append(.{ .path = joined, .length = length, .offset = r.at, .padding = a.padding, .executable = a.executable });
        }
        return r.files.items;
    }

    fn filesV2(r: *Reader, tree: Dict, single: bool) Error![]File {
        r.files = .empty;
        r.at = 0;
        if (tree.entries.len == 0) return error.Empty;
        var names: [limits.max_path_depth][]const u8 = undefined;
        names[0] = r.name;
        try r.directory(tree, &names, if (single) 0 else 1);
        return r.files.items;
    }

    fn directory(r: *Reader, dir: Dict, names: *[limits.max_path_depth][]const u8, depth: usize) Error!void {
        if (dir.entries.len == 0) return error.InvalidFileTree;
        for (dir.entries) |e| {
            if (e.value != .dict or e.key.len == 0) return error.InvalidFileTree;
            if (depth == limits.max_path_depth) return error.PathTooLong;
            names[depth] = e.key;
            const node = e.value.dict;
            const leaf = node.get("") orelse {
                try path.checkComponent(e.key);
                try r.directory(node, names, depth + 1);
                continue;
            };
            if (leaf != .dict or node.entries.len != 1) return error.InvalidFileTree;
            const a = try attributes(leaf.dict);
            if (a.padding) return error.InvalidPaddingFile;
            const length = try fileLength(leaf.dict);
            var root: ?merkle.Hash = null;
            if (length != 0) {
                const s = leaf.dict.getString("pieces root") orelse return error.InvalidFileTree;
                if (s.len != 32 or std.mem.eql(u8, s, &merkle.zero)) return error.InvalidFileTree;
                root = s[0..32].*;
            }
            // Empty files take no place, so they need no alignment either.
            const offset = if (length == 0) r.at else std.mem.alignForward(u64, r.at, r.piece_length);
            try r.append(.{
                .path = try path.join(r.arena, names[0 .. depth + 1]),
                .length = length,
                .offset = offset,
                .executable = a.executable,
                .root = root,
            });
        }
    }
};

/// Give the version 1 files of a hybrid their roots, if both halves mean the same files at the
/// same places.
fn merge(v1: []File, v2: []const File, piece_length: u32) Error!void {
    var i: usize = 0;
    for (v1) |*f| {
        if (f.padding) {
            if (f.length == 0) return error.InconsistentHybrid;
            continue;
        }
        if (i == v2.len) return error.InconsistentHybrid;
        const g = &v2[i];
        i += 1;
        if (f.length != g.length or !std.mem.eql(u8, f.path, g.path)) return error.InconsistentHybrid;
        if (f.length != 0 and f.offset != g.offset) return error.InconsistentHybrid;
        if (f.executable != g.executable) return error.InconsistentHybrid;
        f.root = g.root;
    }
    if (i != v2.len) return error.InconsistentHybrid;
    // A piece of nothing but padding would have no hash in version 2.
    var end: u64 = 0;
    for (v2) |*g| end = @max(end, g.end());
    if (v1.len != 0 and v1[v1.len - 1].end() > std.mem.alignForward(u64, end, piece_length)) return error.InconsistentHybrid;
}

fn checkConflicts(arena: Allocator, files: []const File) Error!void {
    const paths = try arena.alloc([]const u8, files.len);
    var n: usize = 0;
    for (files) |*f| if (!f.padding) {
        paths[n] = f.path;
        n += 1;
    };
    if (n > limits.max_files) return error.TooManyFiles;
    std.mem.sortUnstable([]const u8, paths[0..n], {}, path.lessThan);
    // In this order whatever is below a path comes right after it.
    for (1..n) |i| {
        const a, const b = .{ paths[i - 1], paths[i] };
        if (std.mem.startsWith(u8, b, a) and (b.len == a.len or b[a.len] == '/')) return error.PathConflict;
    }
}

/// The files longer than `over` in the order of their roots.
fn byRoot(arena: Allocator, files: []File, over: u64) Error![]*File {
    var list: std.ArrayList(*File) = .empty;
    for (files) |*f| if (f.root != null and f.length > over) try list.append(arena, f);
    std.mem.sortUnstable(*File, list.items, {}, struct {
        fn less(_: void, a: *File, b: *File) bool {
            return std.mem.order(u8, &a.root.?, &b.root.?) == .lt;
        }
    }.less);
    return list.items;
}

/// Files with one root have the same contents, so the same length.
fn checkRoots(arena: Allocator, files: []File) Error!void {
    const list = try byRoot(arena, files, 0);
    if (list.len == 0) return;
    for (list[0 .. list.len - 1], list[1..]) |a, b| {
        if (a.length != b.length and std.mem.eql(u8, &a.root.?, &b.root.?)) return error.InvalidFileTree;
    }
}

fn setLayers(arena: Allocator, m: *Metainfo, layers: Dict) Error!void {
    // Files in the order of their roots, as the dictionary's keys are.
    const wanting = try byRoot(arena, m.files, m.piece_length);
    var i: usize = 0;
    for (layers.entries) |e| {
        if (e.key.len != 32 or e.value != .string) return error.InvalidPieceLayers;
        while (i < wanting.len and std.mem.order(u8, &wanting[i].root.?, e.key) == .lt) i += 1;
        const first = i;
        while (i < wanting.len and std.mem.eql(u8, &wanting[i].root.?, e.key)) : (i += 1) {
            const f = wanting[i];
            if (i == first and !layerFits(f, m.pieceLayer(), e.value.string)) return error.InvalidPieceLayers;
            f.layer = e.value.string;
        }
        if (i == first) return error.InvalidPieceLayers;
    }
}

fn parseTrackers(arena: Allocator, top: Dict) Error![]const []const []const u8 {
    var tiers: std.ArrayList([]const []const u8) = .empty;
    var count: usize = 0;
    if (top.get("announce-list")) |list| {
        if (list != .list) return error.InvalidTrackers;
        for (list.list) |tier| {
            if (tier != .list) return error.InvalidTrackers;
            var urls: std.ArrayList([]const u8) = .empty;
            for (tier.list) |u| {
                if (u != .string or count == limits.max_trackers) return error.InvalidTrackers;
                count += 1;
                try urls.append(arena, try trackerUrl(u.string));
            }
            if (urls.items.len != 0) try tiers.append(arena, urls.items);
        }
    }
    if (tiers.items.len != 0) return tiers.items;
    const one = top.get("announce") orelse return &.{};
    if (one != .string) return error.InvalidTrackers;
    if (one.string.len == 0) return &.{};
    const url = try arena.dupe([]const u8, &.{try trackerUrl(one.string)});
    return try arena.dupe([]const []const u8, &.{url});
}

/// Visible ASCII only: it goes into requests and onto terminals.
pub fn trackerUrl(given: []const u8) error{InvalidTrackers}![]const u8 {
    const url = std.mem.trim(u8, given, " \t\r\n");
    if (url.len == 0 or url.len > limits.max_url) return error.InvalidTrackers;
    for (url) |c| if (c <= 0x20 or c >= 0x7f) return error.InvalidTrackers;
    return url;
}
