//! Metal beyond compute kernels: render pipelines, passes and textures, by message sends. Numbers
//! are the enum values in the macOS SDK's Metal headers.

const std = @import("std");
const zwin = @import("zwin");
const objc = zwin.objc;
const metal = zwin.metal;
const Id = objc.Id;
const msg = objc.msg;

pub const Format = enum(usize) { none = 0, r8 = 10, bgra8 = 80, bgra8_srgb = 81, rg11b10 = 92, rgba16f = 115, depth32 = 252 };
pub const Blend = enum { none, over, premultiplied, add };
pub const Compare = enum(usize) { always = 7, less_equal = 3, greater_equal = 6 };

const yes: objc.Bool = 1;

/// Own a reference past the current autorelease pool.
fn nth(array: Id, i: usize) Id {
    return msg(Id, array, "objectAtIndexedSubscript:", .{i});
}

pub const PipelineOptions = struct {
    vertex: []const u8,
    /// None for a pass that writes depth only.
    fragment: ?[]const u8 = null,
    color: Format = .none,
    depth: Format = .none,
    samples: usize = 1,
    blend: Blend = .none,
};

pub fn pipeline(d: metal.Device, lib: Id, o: PipelineOptions) error{ShaderError}!Id {
    const pool = objc.Pool.begin();
    defer pool.end();
    const desc = objc.new("MTLRenderPipelineDescriptor");
    defer objc.release(desc);
    const vf = msg(?Id, lib, "newFunctionWithName:", .{objc.string(o.vertex)}) orelse return error.ShaderError;
    defer objc.release(vf);
    msg(void, desc, "setVertexFunction:", .{vf});
    if (o.fragment) |name| {
        const ff = msg(?Id, lib, "newFunctionWithName:", .{objc.string(name)}) orelse return error.ShaderError;
        msg(void, desc, "setFragmentFunction:", .{ff});
        objc.release(ff);
    }
    msg(void, desc, "setRasterSampleCount:", .{o.samples});
    msg(void, desc, "setDepthAttachmentPixelFormat:", .{@intFromEnum(o.depth)});
    if (o.color != .none) {
        const c = nth(msg(Id, desc, "colorAttachments", .{}), 0);
        msg(void, c, "setPixelFormat:", .{@intFromEnum(o.color)});
        if (o.blend != .none) {
            const zero: usize = 0;
            const one: usize = 1;
            const alpha: usize = 4;
            const less_alpha: usize = 5;
            msg(void, c, "setBlendingEnabled:", .{yes});
            msg(void, c, "setSourceRGBBlendFactor:", .{if (o.blend == .over) alpha else one});
            msg(void, c, "setDestinationRGBBlendFactor:", .{if (o.blend == .add) one else less_alpha});
            msg(void, c, "setSourceAlphaBlendFactor:", .{zero});
            msg(void, c, "setDestinationAlphaBlendFactor:", .{one});
        }
    }
    var err: ?Id = null;
    return msg(?Id, d.device, "newRenderPipelineStateWithDescriptor:error:", .{ desc, &err }) orelse {
        if (err) |e| std.debug.print("{s}\n", .{objc.utf8Of(msg(Id, e, "localizedDescription", .{}))});
        return error.ShaderError;
    };
}

pub fn depthState(d: metal.Device, compare: Compare, writes: bool) Id {
    const desc = objc.new("MTLDepthStencilDescriptor");
    defer objc.release(desc);
    msg(void, desc, "setDepthCompareFunction:", .{@intFromEnum(compare)});
    msg(void, desc, "setDepthWriteEnabled:", .{@as(objc.Bool, @intFromBool(writes))});
    return msg(Id, d.device, "newDepthStencilStateWithDescriptor:", .{desc});
}

pub const TextureOptions = struct {
    format: Format,
    w: usize,
    h: usize,
    samples: usize = 1,
    layers: usize = 0,
    /// Smaller copies, counting the full one.
    levels: usize = 1,
    /// Drawn into; written by kernels.
    target: bool = false,
    write: bool = false,
    /// Lives only inside one pass, in the GPU's own tile memory.
    memoryless: bool = false,
    /// The CPU fills it.
    shared: bool = false,
};

pub fn texture(d: metal.Device, o: TextureOptions) error{OutOfMemory}!Id {
    const desc = objc.new("MTLTextureDescriptor");
    defer objc.release(desc);
    const kind: usize = if (o.samples > 1) 4 else if (o.layers > 0) 3 else 2;
    msg(void, desc, "setTextureType:", .{kind});
    msg(void, desc, "setPixelFormat:", .{@intFromEnum(o.format)});
    msg(void, desc, "setWidth:", .{o.w});
    msg(void, desc, "setHeight:", .{o.h});
    if (o.samples > 1) msg(void, desc, "setSampleCount:", .{o.samples});
    if (o.layers > 0) msg(void, desc, "setArrayLength:", .{o.layers});
    if (o.levels > 1) msg(void, desc, "setMipmapLevelCount:", .{o.levels});
    const read: usize = if (o.memoryless) 0 else 1;
    const usage = read | (if (o.write) @as(usize, 2) else 0) | (if (o.target) @as(usize, 4) else 0);
    msg(void, desc, "setUsage:", .{usage});
    const mode: usize = if (o.memoryless) 3 else if (o.shared) 0 else 2;
    msg(void, desc, "setStorageMode:", .{mode});
    return msg(?Id, d.device, "newTextureWithDescriptor:", .{desc}) orelse error.OutOfMemory;
}

const Clear = extern struct { r: f64 = 0, g: f64 = 0, b: f64 = 0, a: f64 = 1 };

pub const PassOptions = struct {
    color: ?Id = null,
    /// Where the samples of `color` are averaged to.
    resolve: ?Id = null,
    depth: ?Id = null,
    clear_depth: f64 = 1,
    keep_depth: bool = false,
};

/// One render pass being encoded.
pub const Pass = struct {
    e: Id,

    pub fn begin(c: metal.Commands, o: PassOptions) Pass {
        const store_none: usize = 0;
        const store: usize = 1;
        const resolve: usize = 2;
        const load_none: usize = 0;
        const load_clear: usize = 2;
        const desc = msg(Id, objc.class("MTLRenderPassDescriptor"), "renderPassDescriptor", .{});
        if (o.color) |t| {
            const a = nth(msg(Id, desc, "colorAttachments", .{}), 0);
            msg(void, a, "setTexture:", .{t});
            // Every pixel is drawn over: by the sky, or by the finishing triangle.
            msg(void, a, "setLoadAction:", .{load_none});
            if (o.resolve) |r| msg(void, a, "setResolveTexture:", .{r});
            msg(void, a, "setStoreAction:", .{if (o.resolve != null) resolve else store});
        }
        if (o.depth) |t| {
            const a = msg(Id, desc, "depthAttachment", .{});
            msg(void, a, "setTexture:", .{t});
            msg(void, a, "setLoadAction:", .{load_clear});
            msg(void, a, "setClearDepth:", .{o.clear_depth});
            msg(void, a, "setStoreAction:", .{if (o.keep_depth) store else store_none});
        }
        return .{ .e = msg(Id, c.buffer, "renderCommandEncoderWithDescriptor:", .{desc}) };
    }
    pub fn end(p: Pass) void {
        msg(void, p.e, "endEncoding", .{});
    }
    pub fn use(p: Pass, state: Id) void {
        msg(void, p.e, "setRenderPipelineState:", .{state});
    }
    pub fn depth(p: Pass, state: Id) void {
        msg(void, p.e, "setDepthStencilState:", .{state});
    }
    /// Skip faces turned away. Front faces wind counterclockwise.
    pub fn cullBack(p: Pass) void {
        const ccw: usize = 1;
        const back: usize = 2;
        msg(void, p.e, "setFrontFacingWinding:", .{ccw});
        msg(void, p.e, "setCullMode:", .{back});
    }
    pub fn vertexBuffer(p: Pass, b: Id, offset: usize, slot: usize) void {
        msg(void, p.e, "setVertexBuffer:offset:atIndex:", .{ b, offset, slot });
    }
    pub fn fragmentBuffer(p: Pass, b: Id, offset: usize, slot: usize) void {
        msg(void, p.e, "setFragmentBuffer:offset:atIndex:", .{ b, offset, slot });
    }
    pub fn fragmentTexture(p: Pass, t: Id, slot: usize) void {
        msg(void, p.e, "setFragmentTexture:atIndex:", .{ t, slot });
    }
    pub fn fragmentSampler(p: Pass, s: Id, slot: usize) void {
        msg(void, p.e, "setFragmentSamplerState:atIndex:", .{ s, slot });
    }
    /// A few bytes that go with the commands; `value` need not outlive the call.
    pub fn fragmentValue(p: Pass, value: anytype, slot: usize) void {
        msg(void, p.e, "setFragmentBytes:length:atIndex:", .{ @as(*const anyopaque, value), @as(usize, @sizeOf(@TypeOf(value.*))), slot });
    }
    pub fn triangle(p: Pass) void {
        const triangles: usize = 3;
        msg(void, p.e, "drawPrimitives:vertexStart:vertexCount:", .{ triangles, @as(usize, 0), @as(usize, 3) });
    }
    pub fn quads(p: Pass, n: usize) void {
        const strip: usize = 4;
        msg(void, p.e, "drawPrimitives:vertexStart:vertexCount:instanceCount:", .{ strip, @as(usize, 0), @as(usize, 4), n });
    }
    pub fn indexed(p: Pass, index: Id, first_index: usize, count: usize, base_vertex: usize, first: usize, instances: usize) void {
        const triangles: usize = 3;
        const u32_index: usize = 1;
        msg(void, p.e, "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:baseVertex:baseInstance:", .{
            triangles, count, u32_index, index, first_index * 4, instances, @as(isize, @intCast(base_vertex)), first,
        });
    }
};

const Region = extern struct { x: usize = 0, y: usize = 0, z: usize = 0, w: usize, h: usize, d: usize = 1 };

/// Copy a page of bytes into one layer of a shared texture.
pub fn upload(t: Id, layer: usize, bytes: []const u8, w: usize, h: usize) void {
    std.debug.assert(bytes.len >= w * h);
    msg(void, t, "replaceRegion:mipmapLevel:slice:withBytes:bytesPerRow:bytesPerImage:", .{
        Region{ .w = w, .h = h }, @as(usize, 0), layer, @as(*const anyopaque, bytes.ptr), w, w * h,
    });
}

/// Copy one level of a picture into a shared texture of four-byte pixels.
pub fn uploadLevel(t: Id, level: usize, pixels: []const u32, w: usize, h: usize) void {
    std.debug.assert(pixels.len >= w * h);
    msg(void, t, "replaceRegion:mipmapLevel:slice:withBytes:bytesPerRow:bytesPerImage:", .{
        Region{ .w = w, .h = h }, level, @as(usize, 0), @as(*const anyopaque, pixels.ptr), w * 4, w * h * 4,
    });
}

pub const Wrap = enum(usize) { clamp = 0, repeat = 2, mirror = 3 };
/// Smooth between texels and between levels.
pub fn sampler(d: metal.Device, x: Wrap, y: Wrap) Id {
    const linear: usize = 1;
    const linear_levels: usize = 2;
    const desc = objc.new("MTLSamplerDescriptor");
    defer objc.release(desc);
    msg(void, desc, "setMinFilter:", .{linear});
    msg(void, desc, "setMagFilter:", .{linear});
    msg(void, desc, "setMipFilter:", .{linear_levels});
    msg(void, desc, "setSAddressMode:", .{@intFromEnum(x)});
    msg(void, desc, "setTAddressMode:", .{@intFromEnum(y)});
    return msg(Id, d.device, "newSamplerStateWithDescriptor:", .{desc});
}
