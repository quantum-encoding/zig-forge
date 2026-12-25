//! The SHA-256 trees of BEP 52: leaves are hashes of 16 KiB blocks, the last of which may be
//! shorter; leaves beyond the end of the file are zero. Layer 0 is the leaves.

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const block_length = 16 << 10;
pub const Hash = [32]u8;
pub const zero: Hash = @splat(0);

/// Layers above the leaves in the largest tree there can be (2^63 bytes).
pub const max_layers = 50;

pub fn leaf(block: []const u8) Hash {
    var out: Hash = undefined;
    Sha256.hash(block, &out, .{});
    return out;
}

pub fn parent(left: *const Hash, right: *const Hash) Hash {
    var h = Sha256.init(.{});
    h.update(left);
    h.update(right);
    return h.finalResult();
}

/// The root of a tree of 2^`layer` zero leaves: what stands beyond the end of the file.
pub fn padding(layer: usize) Hash {
    var h = zero;
    for (0..layer) |_| h = parent(&h, &h);
    return h;
}

/// Layers above `count` hashes until there is one.
pub fn layersAbove(count: u64) usize {
    return if (count <= 1) 0 else 64 - @clz(count - 1);
}

pub fn blockCount(length: u64) u64 {
    return parts(length, block_length);
}

/// Parts of `each`, which is not zero, that `length` has; the last may be shorter.
pub fn parts(length: u64, each: u64) u64 {
    return length / each + @intFromBool(length % each != 0);
}

/// Hashes in one layer that cover data, for a file of `length` bytes.
pub fn layerLength(length: u64, layer: usize) u64 {
    return parts(blockCount(length), @as(u64, 1) << @intCast(layer));
}

/// A root out of consecutive hashes, taken one at a time; memory does not grow with them.
pub const Accumulator = struct {
    /// The layer the hashes given belong to.
    base: usize = 0,
    /// One pending left sibling for each layer; valid where `count` has a one bit.
    pending: [max_layers]Hash = undefined,
    count: u64 = 0,

    pub fn add(a: *Accumulator, hash: Hash) void {
        var h = hash;
        var layer: usize = 0;
        while (a.count >> @intCast(layer) & 1 != 0) : (layer += 1) h = parent(&a.pending[layer], &h);
        a.pending[layer] = h;
        a.count += 1;
    }

    /// The root of the tree with `layers` layers above the hashes, the missing ones being
    /// padding. At least one hash has been given, and no more than fit.
    pub fn root(a: *const Accumulator, layers: usize) Hash {
        std.debug.assert(a.count != 0 and a.count <= @as(u64, 1) << @intCast(layers));
        if (a.count == @as(u64, 1) << @intCast(layers)) return a.pending[layers];
        var pad = padding(a.base);
        var h = pad;
        for (0..layers) |layer| {
            // `h` is the subtree that begins where the given hashes, cut to this layer, end.
            h = if (a.count >> @intCast(layer) & 1 != 0) parent(&a.pending[layer], &h) else parent(&h, &pad);
            pad = parent(&pad, &pad);
        }
        return h;
    }
};

/// The root above one layer of a file: `hashes` are 32 bytes each.
pub fn rootOfLayer(hashes: []const u8, layer: usize) Hash {
    var a: Accumulator = .{ .base = layer };
    var i: usize = 0;
    while (i + 32 <= hashes.len) : (i += 32) a.add(hashes[i..][0..32].*);
    return a.root(layersAbove(a.count));
}

/// The root of a file, or of one piece of it, held in memory. `layers` is the height of the
/// tree it stands in: `layersAbove(blockCount(data.len))` for a file of its own.
pub fn rootOfData(data: []const u8, layers: usize) Hash {
    var a: Accumulator = .{};
    var rest = data;
    while (rest.len != 0) {
        const n = @min(rest.len, block_length);
        a.add(leaf(rest[0..n]));
        rest = rest[n..];
    }
    return a.root(layers);
}

/// Whether `hash`, at `index` of its layer, and its uncles from the lowest up lead to `root`.
pub fn proves(hash: Hash, index: u64, uncles: []const u8, root: *const Hash) bool {
    var h = hash;
    var at = index;
    var i: usize = 0;
    while (i + 32 <= uncles.len) : (i += 32) {
        const uncle = uncles[i..][0..32];
        h = if (at & 1 == 0) parent(&h, uncle) else parent(uncle, &h);
        at >>= 1;
    }
    return at == 0 and std.mem.eql(u8, &h, root);
}
