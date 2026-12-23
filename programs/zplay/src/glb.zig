//! Reads a glTF 2.0 binary file (.glb): triangles, materials with their pictures, the tree of
//! nodes, skins and animation clips. The file is taken for untrusted input. Every offset, count
//! and index is checked before it is used, sizes are capped by `Limits`, and what is not
//! supported is refused by name: a model either loads whole or does not load.
//!
//! Not supported: data outside the file, sparse accessors, compressed geometry, points and
//! lines, morph targets, more than four joints a vertex, a second set of texture coordinates,
//! cut-out transparency, and any extension a file says it cannot do without. Cameras, lights and
//! tangents are skipped; the renderers work the tangents out.

const std = @import("std");
const m = @import("math.zig");
const mesh = @import("mesh.zig");
const picture = @import("picture");
const V = m.V;
const Placement = m.Placement;
const Allocator = std.mem.Allocator;

pub const Error = error{
    OutOfMemory,
    /// The bytes break the format's own rules.
    BadFile,
    /// A valid file that uses something listed above.
    Unsupported,
    /// More than `Limits` allows.
    TooLarge,
};

pub const Limits = struct {
    bytes: usize = 256 << 20,
    json: usize = 4 << 20,
    vertices: usize = 2_000_000,
    triangles: usize = 2_000_000,
    nodes: usize = 4096,
    joints: usize = 256,
    images: usize = 32,
    /// Of all pictures together.
    pixels: usize = 100_000_000,
    /// Key times and values of all clips together.
    keys: usize = 4_000_000,
};

/// Read by the shaders as it is.
pub const Extra = extern struct {
    uv: [2]f32 = .{ 0, 0 },
    joints: [4]u16 = @splat(0),
    /// Parts of 65535, together exactly that.
    weights: [4]u16 = .{ 65535, 0, 0, 0 },
};

pub const Part = struct {
    verts: []mesh.Vertex,
    extras: []Extra,
    tris: [][3]u32,
    /// None is a plain white surface.
    material: ?u16,
    skinned: bool,
};

pub const Wrap = enum(u2) { repeat, clamp, mirror };
pub const Texture = struct { image: u16, wrap: [2]Wrap = .{ .repeat, .repeat } };

pub const Material = struct {
    /// Linear, and alpha.
    base: [4]f32 = .{ 1, 1, 1, 1 },
    emissive: [3]f32 = .{ 0, 0, 0 },
    metal: f32 = 1,
    rough: f32 = 1,
    /// How strongly the normal map bends, and the occlusion map darkens.
    bend: f32 = 1,
    occlude: f32 = 1,
    base_map: ?Texture = null,
    normal_map: ?Texture = null,
    /// Roughness in green, metal in blue.
    rough_map: ?Texture = null,
    /// In red.
    occlude_map: ?Texture = null,
    emissive_map: ?Texture = null,
    glass: bool = false,
    two_sided: bool = false,
};

/// 0xAARRGGBB, not premultiplied; colour under full transparency is lost.
pub const Image = struct { w: u32, h: u32, pixels: []u32 };

/// Scale, then turn by a unit quaternion (x, y, z, w), then move.
pub const Trs = struct {
    move: V = .{ 0, 0, 0, 0 },
    turn: V = .{ 0, 0, 0, 1 },
    scale: V = .{ 1, 1, 1, 0 },

    pub fn placement(t: Trs) Placement {
        const x = t.turn[0];
        const y = t.turn[1];
        const z = t.turn[2];
        const w = t.turn[3];
        return .{
            .x = m.v3(1 - 2 * (y * y + z * z), 2 * (x * y + z * w), 2 * (x * z - y * w)) * m.all(t.scale[0]),
            .y = m.v3(2 * (x * y - z * w), 1 - 2 * (x * x + z * z), 2 * (y * z + x * w)) * m.all(t.scale[1]),
            .z = m.v3(2 * (x * z + y * w), 2 * (y * z - x * w), 1 - 2 * (x * x + y * y)) * m.all(t.scale[2]),
            .at = t.move,
        };
    }
};

pub const Node = struct {
    name: []const u8,
    /// Always earlier in the list than the node itself.
    parent: ?u16,
    rest: Trs,
    /// Set where the file gives a matrix, which no clip may move.
    fixed: ?Placement,
    /// The parts it shows: a run of `File.parts`.
    first: u32 = 0,
    count: u32 = 0,
    skin: ?u16 = null,
};

pub const Skin = struct { joints: []u16, inverse: []Placement };

pub const Path = enum { move, turn, scale };
pub const Ease = enum { linear, step, cubic };
pub const Track = struct {
    node: u16,
    path: Path,
    ease: Ease,
    times: []f32,
    /// One a key; for `cubic` three: the tangent in, the value, the tangent out.
    values: []V,
};
pub const Clip = struct { name: []const u8, length: f32, tracks: []Track };

pub const File = struct {
    arena: std.heap.ArenaAllocator,
    /// Holds the parts and the pictures.
    art: std.heap.ArenaAllocator,
    parts: []Part,
    materials: []Material,
    images: []Image,
    /// Those of the file's scene, parents first.
    nodes: []Node,
    skins: []Skin,
    clips: []Clip,

    pub fn deinit(f: *File) void {
        f.arena.deinit();
        f.art.deinit();
    }
    /// Give back the parts and pictures, once a `Model` has copied them. The rest stays.
    pub fn dropArt(f: *File) void {
        _ = f.art.reset(.free_all);
        f.parts = &.{};
        f.images = &.{};
    }
    pub fn node(f: *const File, name: []const u8) ?u16 {
        for (f.nodes, 0..) |n, i| if (std.mem.eql(u8, n.name, name)) return @intCast(i);
        return null;
    }
    pub fn clip(f: *const File, name: []const u8) ?u16 {
        for (f.clips, 0..) |c, i| if (std.mem.eql(u8, c.name, name)) return @intCast(i);
        return null;
    }
};

/// The parts of the format's JSON that are used. Names are the format's.
const J = struct {
    const Doc = struct {
        asset: struct { version: []const u8, minVersion: ?[]const u8 = null },
        extensionsRequired: []const []const u8 = &.{},
        scene: ?u32 = null,
        scenes: []const struct { nodes: []const u32 = &.{} } = &.{},
        nodes: []const JNode = &.{},
        meshes: []const struct { primitives: []const Primitive } = &.{},
        accessors: []const Accessor = &.{},
        bufferViews: []const View = &.{},
        buffers: []const struct { uri: ?[]const u8 = null, byteLength: u64 } = &.{},
        materials: []const JMaterial = &.{},
        textures: []const struct { sampler: ?u32 = null, source: ?u32 = null } = &.{},
        samplers: []const struct { wrapS: u32 = 10497, wrapT: u32 = 10497 } = &.{},
        images: []const struct { uri: ?[]const u8 = null, bufferView: ?u32 = null } = &.{},
        skins: []const struct { inverseBindMatrices: ?u32 = null, joints: []const u32 } = &.{},
        animations: []const JAnimation = &.{},
    };
    const JNode = struct {
        name: []const u8 = "",
        children: []const u32 = &.{},
        mesh: ?u32 = null,
        skin: ?u32 = null,
        matrix: ?[16]f32 = null,
        translation: ?[3]f32 = null,
        rotation: ?[4]f32 = null,
        scale: ?[3]f32 = null,
    };
    const Primitive = struct {
        attributes: struct {
            POSITION: ?u32 = null,
            NORMAL: ?u32 = null,
            TEXCOORD_0: ?u32 = null,
            COLOR_0: ?u32 = null,
            JOINTS_0: ?u32 = null,
            WEIGHTS_0: ?u32 = null,
            JOINTS_1: ?u32 = null,
        },
        indices: ?u32 = null,
        material: ?u32 = null,
        mode: u32 = 4,
        targets: ?[]const std.json.ArrayHashMap(u32) = null,
    };
    const Accessor = struct {
        bufferView: ?u32 = null,
        byteOffset: u64 = 0,
        componentType: u32,
        normalized: bool = false,
        count: u64,
        type: enum { SCALAR, VEC2, VEC3, VEC4, MAT2, MAT3, MAT4 },
        sparse: ?struct { count: u64 } = null,
    };
    const View = struct { buffer: u32, byteOffset: u64 = 0, byteLength: u64, byteStride: ?u64 = null };
    const Map = struct { index: u32, texCoord: u32 = 0, scale: f32 = 1, strength: f32 = 1 };
    const JMaterial = struct {
        pbrMetallicRoughness: struct {
            baseColorFactor: [4]f32 = .{ 1, 1, 1, 1 },
            baseColorTexture: ?Map = null,
            metallicFactor: f32 = 1,
            roughnessFactor: f32 = 1,
            metallicRoughnessTexture: ?Map = null,
        } = .{},
        normalTexture: ?Map = null,
        occlusionTexture: ?Map = null,
        emissiveTexture: ?Map = null,
        emissiveFactor: [3]f32 = .{ 0, 0, 0 },
        alphaMode: enum { OPAQUE, MASK, BLEND } = .OPAQUE,
        doubleSided: bool = false,
    };
    const JAnimation = struct {
        name: []const u8 = "",
        channels: []const struct { sampler: u32, target: struct { node: ?u32 = null, path: []const u8 } },
        samplers: []const struct { input: u32, output: u32, interpolation: enum { LINEAR, STEP, CUBICSPLINE } = .LINEAR },
    };
};

/// Extensions that change nothing but how numbers are stored, which any accessor here may do.
const known = [_][]const u8{"KHR_mesh_quantization"};

/// Everything returned is copied out of `bytes`.
pub fn read(gpa: Allocator, bytes: []const u8, limits: Limits) Error!File {
    if (bytes.len > limits.bytes) return error.TooLarge;
    const split = try chunks(bytes);
    if (split.json.len > limits.json) return error.TooLarge;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const doc = std.json.parseFromSliceLeaky(J.Doc, scratch.allocator(), split.json, .{ .ignore_unknown_fields = true, .duplicate_field_behavior = .@"error" }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadFile,
    };
    var file: File = undefined;
    file.arena = .init(gpa);
    errdefer file.arena.deinit();
    file.art = .init(gpa);
    errdefer file.art.deinit();
    var r = Reader{ .doc = &doc, .bin = split.bin, .limits = limits, .scratch = scratch.allocator(), .out = file.arena.allocator(), .art = file.art.allocator() };
    try r.header();
    file.images = try r.images();
    file.materials = try r.materials();
    const order = try r.tree();
    file.skins = try r.skins(order);
    file.nodes = try r.nodes(order, file.skins, &file.parts);
    file.clips = try r.clips(order);
    return file;
}

fn chunks(b: []const u8) Error!struct { json: []const u8, bin: []const u8 } {
    if (b.len < 20 or !std.mem.eql(u8, b[0..4], "glTF")) return error.BadFile;
    if (word(b, 4) != 2) return error.Unsupported;
    if (word(b, 8) != b.len) return error.BadFile;
    var json: ?[]const u8 = null;
    var bin: ?[]const u8 = null;
    var at: usize = 12;
    var i: usize = 0;
    while (at < b.len) : (i += 1) {
        if (b.len - at < 8) return error.BadFile;
        const n = word(b, at);
        if (n % 4 != 0 or n > b.len - at - 8) return error.BadFile;
        const body = b[at + 8 ..][0..n];
        const kind = b[at + 4 ..][0..4];
        if (std.mem.eql(u8, kind, "JSON") != (i == 0)) return error.BadFile;
        if (i == 0) json = body;
        if (std.mem.eql(u8, kind, "BIN\x00")) {
            if (i != 1) return error.BadFile;
            bin = body;
        }
        at += 8 + n;
    }
    return .{ .json = json orelse return error.BadFile, .bin = bin orelse &.{} };
}
fn word(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

/// Numbers of one accessor, known to lie inside the file.
const Numbers = struct {
    bytes: []const u8,
    stride: usize,
    count: usize,
    width: usize,
    kind: Kind,
    normalized: bool,

    const Kind = enum(u32) {
        i8 = 5120,
        u8 = 5121,
        i16 = 5122,
        u16 = 5123,
        u32 = 5125,
        f32 = 5126,

        fn size(k: Kind) usize {
            return switch (k) {
                .i8, .u8 => 1,
                .i16, .u16 => 2,
                .u32, .f32 => 4,
            };
        }
    };

    fn whole(n: *const Numbers, i: usize, c: usize) u32 {
        const at = i * n.stride + c * n.kind.size();
        return switch (n.kind) {
            .u8 => n.bytes[at],
            .u16 => std.mem.readInt(u16, n.bytes[at..][0..2], .little),
            .u32 => std.mem.readInt(u32, n.bytes[at..][0..4], .little),
            else => unreachable,
        };
    }
    fn float(n: *const Numbers, i: usize, c: usize) f32 {
        const at = i * n.stride + c * n.kind.size();
        const b = n.bytes[at..];
        return switch (n.kind) {
            .f32 => @bitCast(std.mem.readInt(u32, b[0..4], .little)),
            .u32 => @floatFromInt(std.mem.readInt(u32, b[0..4], .little)),
            .u8 => scaled(b[0], 255, n.normalized),
            .u16 => scaled(std.mem.readInt(u16, b[0..2], .little), 65535, n.normalized),
            .i8 => scaled(@as(i8, @bitCast(b[0])), 127, n.normalized),
            .i16 => scaled(std.mem.readInt(i16, b[0..2], .little), 32767, n.normalized),
        };
    }
    fn scaled(x: anytype, full: f32, normalized: bool) f32 {
        const v: f32 = @floatFromInt(x);
        return if (normalized) @max(v / full, -1) else v;
    }
    /// The first components of element `i`, all finite.
    fn vec(n: *const Numbers, i: usize, comptime w: usize) Error![w]f32 {
        var o: [w]f32 = undefined;
        for (&o, 0..) |*x, c| {
            x.* = n.float(i, c);
            if (!std.math.isFinite(x.*)) return error.BadFile;
        }
        return o;
    }
};

const Order = struct {
    /// The file's node numbers, parents first.
    list: []const u32,
    parent: []const ?u16,
    /// From the file's number to a place in `list`.
    place: []const ?u16,
};

const Reader = struct {
    doc: *const J.Doc,
    bin: []const u8,
    limits: Limits,
    scratch: Allocator,
    out: Allocator,
    art: Allocator,
    verts: usize = 0,
    tris: usize = 0,
    keys: usize = 0,

    fn header(r: *Reader) Error!void {
        const d = r.doc;
        if (!std.mem.startsWith(u8, d.asset.version, "2.")) return error.Unsupported;
        if (d.asset.minVersion) |v| if (!std.mem.eql(u8, v, "2.0")) return error.Unsupported;
        for (d.extensionsRequired) |e| {
            for (known) |k| {
                if (std.mem.eql(u8, e, k)) break;
            } else return error.Unsupported;
        }
        for (d.buffers, 0..) |b, i| {
            if (b.uri != null or i > 0) return error.Unsupported;
            // The chunk may be padded to a multiple of four.
            if (b.byteLength > r.bin.len or r.bin.len - b.byteLength > 3) return error.BadFile;
        }
    }

    fn get(list: anytype, i: u32) Error!*const std.meta.Child(@TypeOf(list)) {
        return if (i < list.len) &list[i] else error.BadFile;
    }

    fn view(r: *Reader, i: u32) Error![]const u8 {
        const v = try get(r.doc.bufferViews, i);
        if (v.buffer >= r.doc.buffers.len) return error.BadFile;
        const n = r.doc.buffers[v.buffer].byteLength;
        if (v.byteOffset > n or v.byteLength > n - v.byteOffset) return error.BadFile;
        return r.bin[@intCast(v.byteOffset)..][0..@intCast(v.byteLength)];
    }

    fn numbers(r: *Reader, i: u32, widths: []const usize, kinds: []const Numbers.Kind) Error!Numbers {
        const a = try get(r.doc.accessors, i);
        if (a.sparse != null) return error.Unsupported;
        const kind: Numbers.Kind = switch (a.componentType) {
            inline 5120, 5121, 5122, 5123, 5125, 5126 => |k| @enumFromInt(k),
            else => return error.BadFile,
        };
        const width: usize = switch (a.type) {
            .SCALAR => 1,
            .VEC2 => 2,
            .VEC3 => 3,
            .VEC4 => 4,
            .MAT4 => 16,
            // Used by nothing here, and padded in ways of their own.
            .MAT2, .MAT3 => return error.BadFile,
        };
        if (std.mem.indexOfScalar(usize, widths, width) == null or std.mem.indexOfScalar(Numbers.Kind, kinds, kind) == null) return error.BadFile;
        // All zeros, says the format; a use for that is a file this does not serve.
        const v = a.bufferView orelse return error.Unsupported;
        const bytes = try r.view(v);
        const size = width * kind.size();
        const stride = r.doc.bufferViews[v].byteStride orelse size;
        if (stride < size or stride > 252 or stride % kind.size() != 0 or a.byteOffset % kind.size() != 0) return error.BadFile;
        if (a.count == 0 or a.count > bytes.len) return error.BadFile;
        // No overflow: count is at most the file's size, and stride at most 252.
        const need = (a.count - 1) * stride + size;
        if (a.byteOffset > bytes.len or need > bytes.len - a.byteOffset) return error.BadFile;
        return .{ .bytes = bytes[@intCast(a.byteOffset)..], .stride = @intCast(stride), .count = @intCast(a.count), .width = width, .kind = kind, .normalized = a.normalized };
    }

    // ---- pictures and materials

    fn images(r: *Reader) Error![]Image {
        const list = r.doc.images;
        if (list.len > r.limits.images) return error.TooLarge;
        const o = try r.art.alloc(Image, list.len);
        var left = r.limits.pixels;
        for (list, o) |j, *q| {
            if (j.uri != null) return error.Unsupported;
            const bytes = try r.view(j.bufferView orelse return error.BadFile);
            const size = try pictureSize(bytes);
            if (size > left) return error.TooLarge;
            left -= size;
            var p = picture.decode(r.scratch, bytes) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.TooLarge => error.TooLarge,
                error.Unsupported => error.Unsupported,
                error.BadImage => error.BadFile,
            };
            defer p.deinit(r.scratch);
            const s = p.surface;
            const pixels = try r.art.alloc(u32, @as(usize, s.width) * s.height);
            for (0..s.height) |y| for (s.row(@intCast(y)), pixels[y * s.width ..][0..s.width]) |c, *d| {
                d.* = straight(c);
            };
            q.* = .{ .w = s.width, .h = s.height, .pixels = pixels };
        }
        return o;
    }
    /// Pixels a picture's own header claims. Only the two formats glTF allows.
    fn pictureSize(b: []const u8) Error!usize {
        if (b.len >= 24 and std.mem.startsWith(u8, b, "\x89PNG\r\n\x1a\n")) {
            const w: usize = std.mem.readInt(u32, b[16..20], .big);
            const h: usize = std.mem.readInt(u32, b[20..24], .big);
            return std.math.mul(usize, w, h) catch error.TooLarge;
        }
        if (!std.mem.startsWith(u8, b, "\xff\xd8\xff")) return error.Unsupported;
        var at: usize = 2;
        while (b.len - at >= 9) {
            if (b[at] != 0xff) return error.BadFile;
            const kind = b[at + 1];
            if (kind == 0xff) {
                at += 1;
                continue;
            }
            const n = std.mem.readInt(u16, b[at + 2 ..][0..2], .big);
            switch (kind) {
                0xc0...0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf => return @as(usize, std.mem.readInt(u16, b[at + 5 ..][0..2], .big)) * std.mem.readInt(u16, b[at + 7 ..][0..2], .big),
                else => {},
            }
            if (n < 2 or n > b.len - at - 2) return error.BadFile;
            at += 2 + @as(usize, n);
        }
        return error.BadFile;
    }
    fn straight(c: u32) u32 {
        const a = c >> 24;
        if (a == 0 or a == 255) return c;
        var o = a << 24;
        inline for (.{ 0, 8, 16 }) |s| o |= @as(u32, @min(255, ((c >> s & 255) * 255 + a / 2) / a)) << s;
        return o;
    }

    fn map(r: *Reader, j: ?J.Map) Error!?Texture {
        const q = j orelse return null;
        const t = try get(r.doc.textures, q.index);
        if (q.texCoord != 0) return error.Unsupported;
        // Without a source the picture is in an extension the file did not say it needs.
        const image = t.source orelse return error.Unsupported;
        if (image >= r.doc.images.len) return error.BadFile;
        var o = Texture{ .image = @intCast(image) };
        if (t.sampler) |i| {
            const s = try get(r.doc.samplers, i);
            for (&o.wrap, [2]u32{ s.wrapS, s.wrapT }) |*w, k| w.* = switch (k) {
                10497 => .repeat,
                33071 => .clamp,
                33648 => .mirror,
                else => return error.BadFile,
            };
        }
        return o;
    }
    fn within(x: f32, lo: f32, hi: f32) Error!f32 {
        return if (x >= lo and x <= hi) x else error.BadFile;
    }
    fn materials(r: *Reader) Error![]Material {
        if (r.doc.materials.len > 256) return error.TooLarge;
        const o = try r.out.alloc(Material, r.doc.materials.len);
        for (r.doc.materials, o) |*j, *q| {
            if (j.alphaMode == .MASK) return error.Unsupported;
            const p = &j.pbrMetallicRoughness;
            q.* = .{
                .base = p.baseColorFactor,
                .emissive = j.emissiveFactor,
                .metal = try within(p.metallicFactor, 0, 1),
                .rough = try within(p.roughnessFactor, 0, 1),
                .base_map = try r.map(p.baseColorTexture),
                .rough_map = try r.map(p.metallicRoughnessTexture),
                .normal_map = try r.map(j.normalTexture),
                .occlude_map = try r.map(j.occlusionTexture),
                .emissive_map = try r.map(j.emissiveTexture),
                .bend = if (j.normalTexture) |t| try within(t.scale, -100, 100) else 1,
                .occlude = if (j.occlusionTexture) |t| try within(t.strength, 0, 1) else 1,
                .glass = j.alphaMode == .BLEND,
                .two_sided = j.doubleSided,
            };
            for (q.base ++ q.emissive) |x| _ = try within(x, 0, 1);
        }
        return o;
    }

    // ---- nodes

    /// The nodes of the scene, each after its parent; refuses a node with two parents or a loop.
    fn tree(r: *Reader) Error!Order {
        const all = r.doc.nodes;
        if (all.len > r.limits.nodes) return error.TooLarge;
        const up = try r.scratch.alloc(?u32, all.len);
        @memset(up, null);
        for (all, 0..) |*n, i| for (n.children) |c| {
            if (c >= all.len or c == i or up[c] != null) return error.BadFile;
            up[c] = @intCast(i);
        };
        const place = try r.scratch.alloc(?u16, all.len);
        @memset(place, null);
        var list: std.ArrayList(u32) = .empty;
        var parent: std.ArrayList(?u16) = .empty;
        if (r.doc.scenes.len > 0) {
            const s = try get(r.doc.scenes, r.doc.scene orelse 0);
            for (s.nodes) |i| {
                if (i >= all.len or up[i] != null or place[i] != null) return error.BadFile;
                place[i] = @intCast(list.items.len);
                try list.append(r.scratch, i);
                try parent.append(r.scratch, null);
            }
        } else for (up, 0..) |p, i| if (p == null) {
            place[i] = @intCast(list.items.len);
            try list.append(r.scratch, @intCast(i));
            try parent.append(r.scratch, null);
        };
        // A node has one parent, so each is reached once, and a loop is never reached at all.
        var at: usize = 0;
        while (at < list.items.len) : (at += 1) for (all[list.items[at]].children) |c| {
            place[c] = @intCast(list.items.len);
            try list.append(r.scratch, c);
            try parent.append(r.scratch, @intCast(at));
        };
        return .{ .list = list.items, .parent = parent.items, .place = place };
    }

    fn matrix(q: [16]f32) Error!Placement {
        for (q) |x| if (!std.math.isFinite(x)) return error.BadFile;
        if (@abs(q[3]) > 1e-5 or @abs(q[7]) > 1e-5 or @abs(q[11]) > 1e-5 or @abs(q[15] - 1) > 1e-5) return error.BadFile;
        return .{ .x = m.v3(q[0], q[1], q[2]), .y = m.v3(q[4], q[5], q[6]), .z = m.v3(q[8], q[9], q[10]), .at = m.v3(q[12], q[13], q[14]) };
    }
    fn unit(q: [4]f32) Error!V {
        const v: V = q;
        const n = @reduce(.Add, v * v);
        if (!(n > 1e-12 and n < 1e12)) return error.BadFile;
        return v / m.all(@sqrt(n));
    }

    fn nodes(r: *Reader, order: Order, skin_list: []const Skin, parts_out: *[]Part) Error![]Node {
        const o = try r.out.alloc(Node, order.list.len);
        var parts: std.ArrayList(Part) = .empty;
        // Nodes that show the same mesh with the same skin share its parts.
        const Run = struct { first: u32, count: u32, skin: ?u32 };
        const runs = try r.scratch.alloc(?Run, r.doc.meshes.len);
        @memset(runs, null);
        for (order.list, order.parent, o) |i, parent, *q| {
            const j = &r.doc.nodes[i];
            if (j.matrix != null and (j.translation != null or j.rotation != null or j.scale != null)) return error.BadFile;
            q.* = .{ .name = try r.out.dupe(u8, j.name), .parent = parent, .rest = .{}, .fixed = if (j.matrix) |k| try matrix(k) else null };
            inline for (.{ "translation", "scale" }, .{ "move", "scale" }) |from, to| if (@field(j, from)) |v| {
                for (v) |x| if (!std.math.isFinite(x)) return error.BadFile;
                @field(q.rest, to) = .{ v[0], v[1], v[2], 0 };
            };
            if (j.rotation) |v| q.rest.turn = try unit(v);
            const id = j.mesh orelse {
                if (j.skin != null) return error.BadFile;
                continue;
            };
            _ = try get(r.doc.meshes, id);
            if (j.skin) |s| {
                if (s >= skin_list.len) return error.BadFile;
                q.skin = @intCast(s);
            }
            const run = if (runs[id] != null and runs[id].?.skin == j.skin) runs[id].? else make: {
                const first: u32 = @intCast(parts.items.len);
                if (r.doc.meshes[id].primitives.len == 0) return error.BadFile;
                for (r.doc.meshes[id].primitives) |*p| try parts.append(r.art, try r.part(p, if (q.skin) |s| skin_list[s].joints.len else null));
                break :make Run{ .first = first, .count = @intCast(parts.items.len - first), .skin = j.skin };
            };
            runs[id] = run;
            q.first = run.first;
            q.count = run.count;
        }
        parts_out.* = parts.items;
        return o;
    }

    fn skins(r: *Reader, order: Order) Error![]Skin {
        if (r.doc.skins.len > r.limits.nodes) return error.TooLarge;
        const o = try r.out.alloc(Skin, r.doc.skins.len);
        for (r.doc.skins, o) |*j, *q| {
            if (j.joints.len == 0) return error.BadFile;
            if (j.joints.len > r.limits.joints) return error.TooLarge;
            q.* = .{ .joints = try r.out.alloc(u16, j.joints.len), .inverse = try r.out.alloc(Placement, j.joints.len) };
            for (j.joints, q.joints) |i, *t| {
                if (i >= order.place.len) return error.BadFile;
                t.* = order.place[i] orelse return error.BadFile;
            }
            @memset(q.inverse, .{});
            if (j.inverseBindMatrices) |i| {
                const n = try r.numbers(i, &.{16}, &.{.f32});
                if (n.count < q.inverse.len) return error.BadFile;
                for (q.inverse, 0..) |*t, k| t.* = try matrix(try n.vec(k, 16));
            }
        }
        return o;
    }

    // ---- triangles

    fn part(r: *Reader, p: *const J.Primitive, joints: ?usize) Error!Part {
        if (p.mode > 6) return error.BadFile;
        if (p.mode != 4 or p.targets != null) return error.Unsupported;
        const a = &p.attributes;
        const packed_ = [_]Numbers.Kind{ .f32, .i8, .u8, .i16, .u16 };
        const at = try r.numbers(a.POSITION orelse return error.Unsupported, &.{3}, &packed_);
        const n = at.count;
        const index: ?Numbers = if (p.indices) |i| try r.numbers(i, &.{1}, &.{ .u8, .u16, .u32 }) else null;
        const corners = if (index) |x| x.count else n;
        if (corners % 3 != 0) return error.BadFile;
        // Without normals every triangle is flat, and has its corners to itself.
        const flat = a.NORMAL == null;
        const count = if (flat) corners else n;
        r.verts += count;
        r.tris += corners / 3;
        if (r.verts > r.limits.vertices or r.tris > r.limits.triangles) return error.TooLarge;
        if (p.material) |i| if (i >= r.doc.materials.len) return error.BadFile;
        if (a.JOINTS_1 != null) return error.Unsupported;

        const tris = try r.art.alloc([3]u32, corners / 3);
        for (tris, 0..) |*t, i| for (t, 0..) |*c, k| {
            c.* = if (index) |*x| x.whole(i * 3 + k, 0) else @intCast(i * 3 + k);
            if (c.* >= n) return error.BadFile;
        };
        const from = try r.scratch.alloc(u32, count);
        for (from, 0..) |*f, i| f.* = @intCast(i);
        if (flat) for (tris, 0..) |*t, i| for (t, 0..) |*c, k| {
            from[i * 3 + k] = c.*;
            c.* = @intCast(i * 3 + k);
        };

        const verts = try r.art.alloc(mesh.Vertex, count);
        const extras = try r.art.alloc(Extra, count);
        for (verts, extras, from) |*v, *e, i| {
            v.* = .{ .at = try at.vec(i, 3), .normal = .{ 0, 1, 0 }, .color = 0xffffffff };
            e.* = .{};
        }
        if (a.NORMAL) |i| {
            const s = try r.numbers(i, &.{3}, &.{ .f32, .i8, .i16 });
            if (s.count != n) return error.BadFile;
            for (verts, from) |*v, k| v.normal = try s.vec(k, 3);
        } else for (tris) |t| {
            const o: V = vec4(verts[t[0]].at);
            const q = m.normalize(m.cross(vec4(verts[t[1]].at) - o, vec4(verts[t[2]].at) - o));
            for (t) |c| verts[c].normal = .{ q[0], q[1], q[2] };
        }
        if (a.TEXCOORD_0) |i| {
            const s = try r.numbers(i, &.{2}, &packed_);
            if (s.count != n) return error.BadFile;
            for (extras, from) |*e, k| e.uv = try s.vec(k, 2);
        }
        if (a.COLOR_0) |i| {
            const s = try r.numbers(i, &.{ 3, 4 }, &.{ .f32, .u8, .u16 });
            if (s.count != n) return error.BadFile;
            for (verts, from) |*v, k| {
                const c = try s.vec(k, 3);
                const alpha = if (s.width == 4) s.float(k, 3) else 1;
                if (!std.math.isFinite(alpha)) return error.BadFile;
                v.color = level(alpha) << 24 | level(encode(c[0])) << 16 | level(encode(c[1])) << 8 | level(encode(c[2]));
            }
        }
        if (joints) |limit| {
            const js = try r.numbers(a.JOINTS_0 orelse return error.BadFile, &.{4}, &.{ .u8, .u16 });
            const ws = try r.numbers(a.WEIGHTS_0 orelse return error.BadFile, &.{4}, &.{ .f32, .u8, .u16 });
            if (js.count != n or ws.count != n) return error.BadFile;
            for (extras, from) |*e, k| {
                const w = try ws.vec(k, 4);
                e.weights = try weights(w);
                for (&e.joints, w, 0..) |*q, x, c| {
                    const j = js.whole(k, c);
                    if (j >= limit) {
                        // Slots that carry no weight are often left as rubbish.
                        if (x > 0) return error.BadFile;
                        q.* = 0;
                    } else q.* = @intCast(j);
                }
            }
        }
        return .{ .verts = verts, .extras = extras, .tris = tris, .material = if (p.material) |i| @intCast(i) else null, .skinned = joints != null };
    }

    fn weights(w: [4]f32) Error![4]u16 {
        var sum: f32 = 0;
        for (w) |x| {
            if (x < 0 or x > 1e6) return error.BadFile;
            sum += x;
        }
        // A vertex that follows nothing goes with its first joint.
        if (sum < 1e-6) return .{ 65535, 0, 0, 0 };
        var o: [4]u16 = undefined;
        var left: i32 = 65535;
        var top: usize = 0;
        for (&o, w, 0..) |*q, x, i| {
            q.* = @intFromFloat(@min(65535, @round(x / sum * 65535)));
            left -= q.*;
            if (q.* > o[top]) top = i;
        }
        o[top] = @intCast(@as(i32, o[top]) + left);
        return o;
    }
    fn vec4(p: [3]f32) V {
        return .{ p[0], p[1], p[2], 0 };
    }
    fn level(x: f32) u32 {
        return @intFromFloat(@round(std.math.clamp(x, 0, 1) * 255));
    }

    // ---- clips

    fn clips(r: *Reader, order: Order) Error![]Clip {
        if (r.doc.animations.len > 1024) return error.TooLarge;
        const o = try r.out.alloc(Clip, r.doc.animations.len);
        for (r.doc.animations, o) |*j, *q| {
            var tracks: std.ArrayList(Track) = .empty;
            var end: f32 = 0;
            var taken: std.AutoHashMapUnmanaged(u32, void) = .empty;
            for (j.channels) |*c| {
                const s = try get(j.samplers, c.sampler);
                if (std.mem.eql(u8, c.target.path, "weights")) return error.Unsupported;
                const path: Path = if (std.mem.eql(u8, c.target.path, "translation")) .move else if (std.mem.eql(u8, c.target.path, "rotation")) .turn else if (std.mem.eql(u8, c.target.path, "scale")) .scale else return error.BadFile;
                // A target without a node is for an extension.
                const id = c.target.node orelse continue;
                if (id >= order.place.len or r.doc.nodes[id].matrix != null) return error.BadFile;
                if ((try taken.getOrPut(r.scratch, id * 4 + @intFromEnum(path))).found_existing) return error.BadFile;
                const place = order.place[id] orelse continue;
                const times = try r.numbers(s.input, &.{1}, &.{.f32});
                const values = try r.numbers(s.output, if (path == .turn) &.{4} else &.{3}, if (path == .turn) &.{ .f32, .i8, .u8, .i16, .u16 } else &.{.f32});
                const ease: Ease = switch (s.interpolation) {
                    .LINEAR => .linear,
                    .STEP => .step,
                    .CUBICSPLINE => .cubic,
                };
                const each: usize = if (ease == .cubic) 3 else 1;
                if (values.count != times.count * each) return error.BadFile;
                r.keys += values.count + times.count;
                if (r.keys > r.limits.keys) return error.TooLarge;
                const t = Track{ .node = place, .path = path, .ease = ease, .times = try r.out.alloc(f32, times.count), .values = try r.out.alloc(V, values.count) };
                var last: f32 = -1;
                for (t.times, 0..) |*x, i| {
                    x.* = (try times.vec(i, 1))[0];
                    if (x.* < 0 or x.* <= last) return error.BadFile;
                    last = x.*;
                }
                end = @max(end, last);
                for (t.values, 0..) |*v, i| {
                    if (path != .turn) {
                        const x = try values.vec(i, 3);
                        v.* = .{ x[0], x[1], x[2], 0 };
                    } else {
                        const x = try values.vec(i, 4);
                        // Tangents of a turn are not turns.
                        v.* = if (each == 3 and i % 3 != 1) x else try unit(x);
                    }
                }
                try tracks.append(r.out, t);
            }
            q.* = .{ .name = try r.out.dupe(u8, j.name), .length = end, .tracks = tracks.items };
        }
        return o;
    }
};

/// sRGB from linear light, by the exact curve.
pub fn encode(x: f32) f32 {
    return if (x <= 0.0031308) x * 12.92 else 1.055 * std.math.pow(f32, x, 1.0 / 2.4) - 0.055;
}
